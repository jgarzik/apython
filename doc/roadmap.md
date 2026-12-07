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

A snapshot for ranking work, measured against CPython 3.12.9: conformance on
2026-12-07 at `8070b709`, single-thread benchmarks on 2026-12-06 at `84d71285`,
free-threaded benchmarks on 2026-12-05 at `5af93cc8`. Re-measure at the end of
each phase; [CONTRIBUTING.md](../CONTRIBUTING.md#measuring) says how.

**Conformance** (`make conformance`, matched by test ID):

| Scope | Passing | Share |
|-------|---------|-------|
| Mission scope | 41,680 of 42,123 | 98.95% |
| Mission scope, test files | 30,462 of 30,860 | 98.71% |
| Mission scope, packages | 11,218 of 11,263 | 99.60% |
| Full denominator | 41,781 of 43,386 | 96.30% |

No crashes in any suite.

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
`check-cpython-source`, `check-stdlib`, `check-pkg`, `check-helgrind`, and
the `EXC_STRICT=1` build.

## What the mission score excludes

Some of CPython's tests exercise its implementation, not Python. The mission
score excludes them and the full-denominator score counts them.
`tests/conformance_scope.txt` records each exclusion and opts individual
behavioral tests guarded by `cpython_only` back in.

| Group | Tests | Needs |
|---|---|---|
| C API and dynamic loading (`test_capi`, `_testcapi` users, `test_cext`, `test_importlib.extension`, ...) | ~1,480 | A C extension ABI. Out of scope |
| `@cpython_only` tests | ~255 | Skipped tests asserting CPython refcounts, object sizes, or C layout; behavioral tests behind the decorator are opted back in via `retest` |
| Subinterpreters | ~210 | A second interpreter state in one process. Deferred, below |
| `test_gdb`, `test_perf_profiler`, `test_asdl_parser` | ~70 | A CPython source build. Out of scope |

## Conformance: the long tail

Remaining mission-scope gaps:

- **Alias modules.** `test_decimal` (`_decimal` alias to `_pydecimal`),
  `test_inspect` (`datetime.timedelta.days` via `_datetime` alias), and
  `test_zoneinfo`.
- **Bytecode layout.** `test_dis` and `test_peepholer` (exact CPython
  bytecode-offset and exception-table layout checks).
- **Remaining edges.** `test_doctest` (builtin slot-wrapper docstrings),
  `test_syntax` (remaining exact-wording doctests), and `test_mmap`
  (`test_around_2GB` virtual-address headroom under `RLIMIT_AS`).
- **Extension-backed skips.** `test_buffer` (`_testbuffer.ndarray`) and the
  remaining `@cpython_only` skips in `tests/conformance_scope.txt`.

Audit `tests/conformance_scope.txt` against the
[scope boundaries](divergences.md#scope-boundaries) when refreshing the
baseline, and re-open any divergence that a sweep shows costing tests.

## Performance

Every suite aggregate is above CPython. Individual microbenchmarks below
0.80x across the per-type suites:

- **Dicts.** `d_update` 0.67x, `d_copy` 0.67x, `d_sorted` 0.68x,
  `d_from_kwargs` 0.79x, `d_kwargs` 0.79x.
- **Sets.** `st_sorted` 0.50x, `st_isub` 0.69x, `st_diff` 0.71x,
  `st_from_gen` 0.72x, `st_frozen_new` 0.78x.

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

## Deferred: subinterpreters

`test_interpreters`, `test__xxsubinterpreters`, and `test__xxinterpchannels`
need isolated per-interpreter state (`sys.modules`, builtins, import state,
interned tables) and cross-interpreter channels within one process.
