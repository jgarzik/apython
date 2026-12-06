# Roadmap

What stands between this tree and its mission, in the order to close it.

**Mission.** A complete Python 3.12 for Linux x86-64, written in assembly and
judged against CPython itself: pass 95% or more of the tests CPython 3.12
passes, never crash on CPython's corpora, and run at or above CPython's speed.

This file owns what is left and in what order. Delete an item when it is
done. [divergences.md](divergences.md) describes where the tree differs from
CPython; any entry there that costs tests is scheduled here like any other
gap.

## Status

A snapshot for ranking work, measured against CPython 3.12.9: conformance and
single-thread benchmarks on 2026-12-06 at `84d71285`, free-threaded benchmarks
on 2026-12-05 at `5af93cc8`. Re-measure at the end of each phase;
[CONTRIBUTING.md](../CONTRIBUTING.md#measuring) says how.

**Conformance** (`make conformance`, matched by test ID):

| Scope | Passing | Share |
|-------|---------|-------|
| Mission scope | 41,331 of 42,226 | 97.88% |
| Mission scope, test files | 30,170 of 30,942 | 97.51% |
| Mission scope, packages | 11,161 of 11,284 | 98.91% |
| Full denominator | 41,427 of 43,389 | 95.48% |

No crashes and no timeouts in any suite. The next target is 98% of mission
scope.

**Performance** (apython speed over CPython's):

| Suite | Ratio |
|-------|-------|
| Core | 1.83x |
| Macro | 1.76x |
| int | 3.05x |
| float | 2.61x |
| list | 1.61x |
| str | 1.50x (varies about 10% run to run) |
| set | 1.34x |
| dict | 1.27x |
| 4 threads, mean scaling | 3.69x |
| 8 threads, scaling range | 6.30x-7.95x |

All gates pass: `make check`, `check-cpython`, `check-source`,
`check-cpython-source`, `check-stdlib`, and the `EXC_STRICT=1` build.

## What the mission score excludes

Some of CPython's tests exercise its implementation, not Python. The mission
score excludes them and the full-denominator score counts them.
`tests/conformance_scope.txt` records each exclusion and opts individual
behavioral tests guarded by `cpython_only` back in.

| Group | Tests | Needs |
|---|---|---|
| C API and dynamic loading (`test_capi`, `_testcapi` users, `test_cext`, `test_importlib.extension`, ...) | ~1,480 | A C extension ABI. Out of scope |
| `@cpython_only` tests | ~510 | Mixed. Many in `test_traceback`, `test_sys_settrace`, `test_call`, and `test_sys` test ordinary behavior behind the decorator; the rest assert refcounts and C layout |
| Subinterpreters | ~210 | A second interpreter state in one process. Deferred, below |
| `test_gdb`, `test_perf_profiler`, `test_asdl_parser` | ~70 | A CPython source build. Out of scope |

## Conformance: the long tail

Suites with the largest remaining mission gaps, by failing tests:

- **Test files.** `test_buffer` 75, `test_dis` 55, `test_array` 39,
  `test_decimal` 34, `test_pickle` 28, `test_sys` 24, `test_datetime` 20,
  `test_threading` 16, `test_time` 13, `test_math` 13 (`gamma`, `lgamma`,
  and n-ary `hypot` round differently), `test_itertools` 12, `test_io` 12,
  `test_re` 12, `test_exceptions` 11, `test_sys_settrace` 10,
  `test_subprocess` 10, `test_coroutines` 8.
- **Packages.** `test_import` 25, `test_importlib` 23, `test_warnings` 19,
  `test_ctypes` 16.

Work these by clustering failure messages across modules, not module by
module. "TypeError not raised" and "AssertionError: ... != ..." span dozens
of modules and mostly reflect small argument-validation or formatting edges.

Audit `tests/conformance_scope.txt` against the
[scope boundaries](divergences.md#scope-boundaries) when refreshing the
baseline, and re-open any divergence that a sweep shows costing tests.

## Performance

Every suite aggregate is above CPython. Individual microbenchmarks below
parity at the snapshot commit:

- **Unpacking and call-ex.** `d_starstar` 0.60x, `d_callex` 0.64x,
  `st_starstar` 0.70x.
- **Set algebra.** `st_union_m` 0.55x, `st_symdiff` 0.56x, `st_issuperset`
  0.60x, `st_inter` and `st_ior` 0.67x, `st_union` 0.71x.
- **Container construction and equality.** `l_from_range` 0.58x, `l_eq`
  0.70x.

Set, dict, list, and tuple fast paths have landed since the snapshot;
re-measure with the per-type bench scripts before working any of these.

Known but unmeasured: `bytearray`'s read-only methods copy into a temporary
`bytes` on each call, because the shared method bodies expect inline data.
Threading a (pointer, length) pair through the bodies removes the allocation.

## Code health

Each item is mechanical but wide.

- **Named argument slots.** Built-ins index their argument vector as raw
  `[reg + N]`. Name the slots as frame offsets are named, and have lint
  require it.
- **Constant strings in `.rodata`.** Many message and name strings sit in
  `.data`. Moving them makes them read-only and packs the writable section.
- **One naming scheme for methods.** `_method_`, `_m_`, and `_dunder_` name
  the same kind of function across files.
- **Hot-path trims, each to be measured.** `rep stosq` in the allocation
  paths, per-opcode fusion of compare-and-branch, and the `ThreadState`
  save and restore on each call. A generic `CALL` of a type retries
  specialization on every call before it reaches `type_call`. Most
  `lea tmp, [rel type]` + `cmp` guards can compare against the address as
  an immediate once the scratch register is proven dead; a liveness pass
  in lint would make that mechanical. [x86-64.md](x86-64.md) lists the
  open techniques from other interpreters.
- **Bare-function alignment in lint.** `check_alignment` judges only framed
  prologues; `tests/align_probe.py` judges bare functions from the binary. A
  source rule must follow mid-body pushes, and is a known gap in the lint
  self-test.
- **Integer-argument wording.** The int converters in `socket`,
  `multiprocessing`, and `posixshmem` report "C ssize_t" where CPython says
  "C long", and `socket.socket(fileno=-N)` raises `ValueError` where CPython
  raises `OSError`.
- **A bound method over a number.** `classmethod(5)` as a class attribute
  crashes when looked up: `method_new` and the readers of `im_func` assume a
  pointer. Check every reader, then let `method_new` take any Value.
- **Stale doc references in comments.** Some source and test comments cite
  `CLAUDE.md`, this file, or `divergences.md` for content those files no
  longer carry. Fix each comment to state its own invariant.

## Deferred: subinterpreters

`test_interpreters`, `test__xxsubinterpreters`, and `test__xxinterpchannels`
need isolated per-interpreter state (`sys.modules`, builtins, import state,
interned tables) and cross-interpreter channels within one process.
