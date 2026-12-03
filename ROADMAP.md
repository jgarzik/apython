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

Every number below was measured on 2026-12-03 against a CPython 3.12.9 built
from `~/tmp/repo/cpython`: conformance at `53601f02`, benchmarks at
`e0c997fb`.  They are a snapshot for ranking, not a
ledger: re-measure at each phase gate.

## Where we are

The latest matched CPython 3.12.9 run (`make conformance`) reports
**40,385 of 42,283** passing test IDs in mission scope (**95.51%**; files
29,362/30,998 = 94.72%, packages 11,023/11,285 = 97.68%) and **40,481 of 43,390**
against the full measured denominator (**93.30%**; files 29,458/31,325, packages
11,023/12,065), with **zero crashes, hangs, or timeouts** across all suites
(but see the intermittent `test_concurrent_futures` hang under Open defects).

The unit, CPython, source, curated CPython-source and stdlib gates pass
(`make check`, `make check-cpython`, `make check-source`,
`make check-cpython-source`, `make check-stdlib`, `make EXC_STRICT=1`).
Against pinned CPython 3.12.9, the core benchmark suite measured **1.82x**
CPython and the macro suite **1.62x**, with **3.60x** mean 4-thread scaling
(6.13x–7.43x at 8 threads) across the free-threaded benchmark suite
(`tests/run_thread_bench.sh`).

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
| The C API & dynamic loading: `test_capi`, `_testcapi` users (`test_call`, `test_dict_version`, `test_embed`, `test_fileutils`), `_testclinic`, `_testbuffer`'s `ndarray`, `test_cext`, `test_cppext`, `test_importlib.extension`, `test_peg_generator.test_c_parser` | ~1,480 | A C extension ABI / `.so` dynamic loader.  Out of scope for the chosen endpoint |
| Subinterpreters: `test_interpreters`, `test__xxsubinterpreters`, `test__xxinterpchannels` | ~210 | A second interpreter state in one process |
| `test_gdb`, `test_perf_profiler`, `test_asdl_parser` | ~70 | A CPython source build |

The mission score excludes named C API, subinterpreter, source-build and
implementation-layout tests. The full-denominator score is reported alongside
it. `tests/conformance_scope.txt` records the current audit and opts individual
behavioural definitions guarded by `cpython_only` into the matched run.

Measured, by running those tests with the implementation name patched to
`cpython`: un-skipping `test_call` exposes a segfault in `test_super_deep`
(deep recursion overruns the C stack).  Mission conformance has crossed the
95% target (**95.51%**); the next target is 96.2%.

## The sequence

Ordered by tests unlocked per unit of work.  Counts are strict (failures plus
excess skips) and overlap a little between rows.  Each phase ends with the
full gate set, both sweeps and the benchmarks.

### Phase 2 -- The platform surface

`posix` and `_socket` are subsets, and the test suite skips rather than fails
on what is missing, so none of this shows in the headline.

- **Sockets (niche Linux families), ~15.** `AF_CAN` (ISO-TP / J1939),
  `AF_ALG` (kernel crypto API / `sendmsg_afalg`), and `AF_QIPCRTR` sockaddr
  packing.
- **`posix` remaining edge calls.** `getpriority`/`setpriority`, `unshare`,
  `tcsetpgrp`, and `execve(fd)` support.
- **`select`, `time`, `mmap`.** A handful of constants each; `clock_settime`.
- **`faulthandler`, 7.** Two all-thread dump tests see extra `_thread` shim
  frames. Stack exhaustion needs an alternate signal stack. Four tests
  exercise CPython's native fatal-error or extension-module reporting.

### Phase 3 -- Remaining introspection & Argument Clinic

- Remaining `test_inspect` (37), `test_pydoc` (16), `test_clinic` (56), and
  `test_funcattrs` (10) edge cases beyond builtin callable types,
  `__text_signature__`/`__doc__`, structseq descriptors, and slot-only
  attributes.

### Phase 4 -- Code objects, the compiler's public face, tracing

- **`ast`.** `feature_version` and type comments are accepted and ignored
  (`test_ast` 40, `test_type_comments` 10); `compile()` of source with a NUL
  byte has the wrong message (`test_compile` 58).
- **Tracing.** `test_sys_settrace` (43): `JumpTestCase` (`f_lineno`
  assignment), and the 'exception' event legacy tracing reports for the
  StopIteration that `INSTRUMENTED_END_SEND` / `END_FOR` raise when an
  `async for` or a `for` exhausts a generator, which our VM does not emit.
  Also `test_pdb` (10), `test_bdb` (4), and `test_cprofile` (10).
- **`co_freevars` order.** Our compiler orders free variables by first use;
  CPython sorts them by name.  Anything that builds a closure by position
  sees the difference (`test_builtin`'s `test_exec_closure`).
- **`tokenize`, 3.** Two variants of the basic tokenizer test expect a
  different indentation error offset. The third checks the compiler's
  diagnostic for invalid source bytes inside an f-string.

### Phase 5 -- Remaining typing edge cases

- Remaining `test_typing` (9), `test_type_params` (26), and `test_types` (14)
  edge cases, plus shares of `test_dataclasses` (12) and `test_functools` (13).

### Phase 6 -- The command line and start-up

- **Interactive mode.** Incomplete-input compilation and continuation,
  `PYTHONSTARTUP`, and `readline`.
  See `test_repl`, `test_code_module`, and `test_readline`.
- **Remaining startup environment variable.** `PYTHONVERBOSE`.
- **`sys`.** `getdlopenflags`; `sys.hash_info.algorithm` and the
  hash values for str and tuple differ (`test_hash`, `test_tuple`).
- Remaining yield: `test_cmd_line` (8), `test_cmd_line_script` (6),
  `test_site`.

### Phase 7 -- Language semantics and diagnostics

- **Finalisation warnings.** No `ResourceWarning` for an unclosed file or
  socket (`test_io` 77, `test_fileio` 9, `test_socket` 22, `test_logging`).
- **Errors the compiler does not raise.** `test_named_expressions` (15),
  `test_exceptions` (35), `test_syntax` (17), `test_grammar` (13),
  `test_scope`, `test_global`, `test_string_literals` (7), `test_eof`,
  `test_future_stmt` (9).
  f-string field errors have fewer distinct messages than CPython, reported
  at the token rather than in the field (`test_fstring` 11).
- **Object model.** A dict subclass used as `exec()` locals does not have
  `__getitem__` consulted; exceptions and `__notes__`; `RecursionError` in
  `isinstance` chains; remaining gaps in `test_descr` (46), `test_builtin`
  (31), `test_class`, `test_super` (10), `test_property`, `test_weakref` (17),
  `test_gc` (22), `test_finalization`.
- **Tracebacks.** `test_traceback` 25 remaining in mission scope.
- **Buffer protocol.** No shaped / multi-dimensional `cast` (`ndim > 1`,
  `shape`/`strides`, nested `tolist()`, tuple indexing); remaining gaps in
  `test_buffer` (84), `test_array` (39), `test_picklebuffer`, and out-of-band
  pickle.

### Phase 8 -- The long tail

Everything left is a module a handful of tests short.  210 suites have a
mission gap; 159 of them are within ten tests and sum to 588.  The larger ones:

`test_decimal` 34, `test_pickle` 30, `test_datetime` 30, `test_re` 28,
`test_time` 25, `test_os` 24, `test_codecs` 21, `test_code` 19,
`test_unicode` 18, `test_threading` 18, `test_coroutines` 18,
`test_asyncgen` 17, `test_memoryio` 15, `test_math` 13 (`gamma`, `lgamma`,
n-ary `hypot` round differently), `test_long` 13, `test_itertools` 12,
`test_posix` 11, `test_codeccallbacks` 11.

And in the packages: `test_importlib` 30, `test_import` 25, `test_warnings` 20,
`test_ctypes` 15, `test_module` 13, `test_dataclasses` 12, `test_unittest` 9.

Work these by clustering failure messages across modules rather than module
by module: "TypeError not raised" and "AssertionError: ... != ..." span dozens
of modules and mostly reflect small argument-validation or formatting edges.

### Phase 9 -- Debt that blocks nothing and costs something

- **Concurrency sanitizer audit:** helgrind/tsan has never been run.

## Performance

At or above CPython in aggregate; the mission says "at or above", so these
rows are owed.  Ratios are apython speed over CPython's.

- **Text:** Non-ASCII indexing is O(n) per access
  (`s_getitem_w` 0.33x) because nothing remembers the last code-point
  position; `split` 0.65-0.75x, `join` with a separator 0.60x, decode 0.71x.
- **Big integers:** `i_big` 0.40x, `i_huge` 0.33x, parse 0.79x.
- **Lists:** `l_append` 0.85x and `c_append` 0.75x, `l_pop_front` 0.53x,
  `l_from_str` 0.56x, `l_insert_front` 0.64x.
- **Dicts and sets:** `d_setdefault` 0.73x, `d_update` 0.33x,
  `st_from_str` 0.42x, `st_update` 0.43x.
- **Float parse** 0.56x; `rfind`/`rindex` are still O(n*m).

## Open defects

- **Uncollectable cycle through a traceback's frames.** Since tracebacks hold
  real frame objects, an asyncio Task whose exception is never retrieved is
  not freed, and `gc.collect()` does not free it either: the cycle runs
  task -> exception -> traceback -> frame `f_back` chain -> the `f_locals`
  snapshot of `lib/_contextvars.py`'s `Context.run` (`callable`, the bound
  `__step`) -> task.  The "exception was never retrieved" handler never runs,
  and the `*_refcycles` tests find the exception still referenced
  (six or seven `test_asyncio` tests).  Simple cycles of the same shape are collected, so one
  link is not traversed or is counted twice; not yet found.
- **`test_concurrent_futures`** hangs intermittently in
  `test_deadlock.ProcessPoolForkExecutorDeadlockTest` under a loaded sweep.
  PR #69's binary hangs there too, more often.

- **`cmath`** fails two of CPython's `test_specific_values` checks (a signed
  zero and a nan); it is libm's, not CPython's own.

## Divergences to revisit

`DIVERGENCES.md` entries that this audit found costing tests are scheduled
above: `faulthandler` (Phase 2), the narrow buffer slot (Phase 7), and the
REPL (Phase 6).
Their entries stay in that file for the
reasoning until the work lands.  What remains is layout and wording that no
test in scope asks about; treat each as a description, not a decision, and
re-open any that a sweep shows costing tests.
