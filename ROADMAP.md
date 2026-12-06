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
`~/tmp/repo/cpython`: conformance and single-thread benchmarks on 2026-12-06
at `84d71285`, free-threaded benchmarks on 2026-12-05 at `5af93cc8`.  They are a
snapshot for ranking, not a ledger: re-measure at each phase gate.

## Where we are

The latest matched CPython 3.12.9 run (`make conformance`) reports
**41,331 of 42,226** passing test IDs in mission scope (**97.88%**; files
30,170/30,942 = 97.51%, packages 11,161/11,284 = 98.91%) and **41,427 of 43,389**
against the full measured denominator (**95.48%**; files 30,266/31,324, packages
11,161/12,065), with **zero crashes** and **zero timeouts** across all suites.

The unit, CPython, source, curated CPython-source and stdlib gates pass
(`make check`, `make check-cpython`, `make check-source`,
`make check-cpython-source`, `make check-stdlib`, `make EXC_STRICT=1`).
Against pinned CPython 3.12.9, the core benchmark suite measured **1.83x**
CPython and the macro suite **1.76x** (int **3.05x**, float **2.61x**,
str **1.50x**, list **1.61x**, set **1.34x**, dict **1.27x**; str swings
about 10% run to run), with
**3.69x** mean 4-thread scaling (6.30x–7.95x at 8 threads) across the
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

Remaining suites with non-trivial mission gaps:

`test_buffer` 75, `test_dis` 55, `test_array` 39, `test_decimal` 34,
`test_pickle` 28, `test_sys` 24, `test_datetime` 20, `test_threading` 16,
`test_time` 13, `test_math` 13 (`gamma`, `lgamma`, n-ary `hypot` round
differently), `test_itertools` 12, `test_io` 12, `test_re` 12,
`test_exceptions` 11, `test_sys_settrace` 10, `test_subprocess` 10,
`test_coroutines` 8.

And in the packages: `test_import` 25, `test_importlib` 23, `test_warnings` 19,
`test_ctypes` 16.

Work these by clustering failure messages across modules rather than module
by module: "TypeError not raised" and "AssertionError: ... != ..." span dozens
of modules and mostly reflect small argument-validation or formatting edges.
Also audit `tests/conformance_scope.txt` against
[DIVERGENCES.md](DIVERGENCES.md#permanent-scope-boundaries) and re-run
`make conformance` to refresh the full matched-ID baseline.

### Deferred architectural track -- Subinterpreters

`test_interpreters`, `test__xxsubinterpreters`, and `test__xxinterpchannels`
require isolated per-interpreter state (`sys.modules`, builtins, import state,
interned tables, and cross-interpreter channels) within a single process.

## Performance

Above CPython in every suite aggregate (1.27x–2.83x); remaining individual
microbenchmarks below parity (apython speed over CPython's):

- **Unpacking and call-ex:** `d_starstar` 0.60x, `d_callex` 0.64x,
  `st_starstar` 0.70x.
- **Set algebra:** `st_union_m` 0.55x, `st_symdiff` 0.56x,
  `st_issuperset` 0.60x, `st_inter`/`st_ior` 0.67x, `st_union` 0.71x.
- **Container construction/equality:** `l_from_range` 0.58x, `l_eq` 0.70x.

## Code health

Deferred from the assembly polish round; each is mechanical but wide.

- **Named argument slots.** Builtins still index their argument vector as raw
  `[reg + N]`; name the slots as frame offsets are named, and let lint require
  it.
- **Constant strings in `.rodata`.** Many message and name strings still sit
  in `.data`; moving them makes them read-only and packs the writable section.
- **One naming scheme for methods.** `_method_`, `_m_` and `_dunder_` all name
  the same kind of function across files.
- **Hot-path trims, each to be measured:** `rep stosq` in the allocation
  paths, per-opcode fusion of compare-and-branch, and the ThreadState
  save/restore on each call.
- **Bare-function alignment in lint.** `check_alignment` judges only framed
  prologues; bare functions are judged by `tests/align_probe.py` from the
  binary.  A source rule needs to follow mid-body pushes and is a known gap in
  the lint self-test.
- **Small int-argument wording.** `socket`, `multiprocessing` and
  `posixshmem`'s int converters report "C ssize_t" where CPython says
  "C long", and `socket.socket(fileno=-N)` raises ValueError where CPython
  raises OSError.

## Divergences to revisit

What remains in `DIVERGENCES.md` is layout and wording that no test in scope
asks about; treat each as a description, not a decision, and re-open any that
a sweep shows costing tests.
