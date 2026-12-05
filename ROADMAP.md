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

Every number below was measured against a CPython 3.12.9 built from
`~/tmp/repo/cpython`: conformance and single-thread benchmarks on 2026-12-05
at `a0585708`, free-threaded scaling on 2026-12-03 at `e0c997fb`.  They are a
snapshot for ranking, not a ledger: re-measure at each phase gate.

## Where we are

The latest matched CPython 3.12.9 run (`make conformance`) reports
**41,155 of 42,224** passing test IDs in mission scope (**97.47%**; files
30,016/30,940 = 97.01%, packages 11,139/11,284 = 98.71%) and **41,251 of 43,387**
against the full measured denominator (**95.08%**; files 30,112/31,322, packages
11,139/12,065), with **zero crashes** and **zero timeouts** across all suites.

The unit, CPython, source, curated CPython-source and stdlib gates pass
(`make check`, `make check-cpython`, `make check-source`,
`make check-cpython-source`, `make check-stdlib`, `make EXC_STRICT=1`).
Against pinned CPython 3.12.9, the core benchmark suite measured **1.88x**
CPython and the macro suite **1.59x** (dict **1.24x**, str **1.50x**), with
**3.60x** mean 4-thread scaling (6.13x–7.43x at 8 threads) across the
free-threaded benchmark suite (`tests/run_thread_bench.sh`).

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

The older scripts (`tests/rc_sweep.sh`, `tests/pkg_probe.sh`) still provide
the legacy aggregate sweep and package floor (`tests/pkg_floor.txt`). Their
aggregate counting is different from the matched-ID report.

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

Mission conformance is at **97.47%**; the next target is 98%.

## The sequence

Ordered by tests unlocked per unit of work.  Counts are strict (failures plus
excess skips) and overlap a little between rows.  Each phase ends with the
full gate set, both sweeps and the benchmarks.

### Phase 8 -- The long tail

Everything left is a module a handful of tests short.  168 suites have a
mission gap; 143 of them are within ten tests and sum to 473.  The larger ones:

`test_buffer` 75, `test_dis` 55, `test_array` 39, `test_sys` 34,
`test_decimal` 34, `test_re` 28, `test_pickle` 28, `test_os` 21,
`test_codecs` 21, `test_datetime` 20, `test_unicode` 17, `test_coroutines` 17,
`test_code` 17, `test_asyncgen` 17, `test_threading` 16, `test_time` 13,
`test_math` 13 (`gamma`, `lgamma`, n-ary `hypot` round differently),
`test_long` 13, `test_itertools` 12, `test_io` 12, `test_exceptions` 11,
`test_sys_settrace` 10, `test_subprocess` 10, `test_codeccallbacks` 10.

And in the packages: `test_import` 25, `test_importlib` 23, `test_warnings` 19,
`test_ctypes` 16, `test_module` 10.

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

## Divergences to revisit

What remains in `DIVERGENCES.md` is layout and wording that no test in scope
asks about; treat each as a description, not a decision, and re-open any that
a sweep shows costing tests.
