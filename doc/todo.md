# Before 1.0

## CPython 3.12.12 compatibility

- Fix the timeout in `test_threading.ThreadingExceptionTests.test_print_exception_gh_102056`.
  The standalone case passes on CPython and times out on apython. Run the
  isolated case and the entire module after the fix.
- Repair the matched conformance scorecard. Send retest rules for imported
  definitions such as `test.pickletester` to the worker that runs them. Give
  the syntax doctest a stable ID so the PEG diagnostic exclusion matches it
  and the behavioral syntax tests remain visible. Check the exit statuses of
  both interpreters in `tests/cpython_source_probe.sh` before comparing output.
- Cover public `memoryview` behavior skipped by `test_buffer` when
  `_testbuffer.ndarray` is unavailable. Use apython-native fixtures for
  casts, assignment, and multidimensional views. Audit the remaining skips
  individually against [divergences.md](divergences.md).
- Refresh the full matched-ID baseline against the version in
  `stdlib/VENDORED`, with user-site packages disabled. Record counts and
  separate crashes, timeouts, behavioral failures, and scope exclusions.

## Performance

The pinned stdlib sweep against a local non-PGO CPython 3.12.12 found the
largest gaps in these areas. See [CONTRIBUTING.md](../CONTRIBUTING.md#measuring)
for the benchmark and profiling commands.

- Profile text iteration, buffered binary reads, and `print(file=...)` over
  the native I/O core. Start with the standard file paths and check custom
  streams, codecs, and newlines when changing them.
- Accelerate `_struct` and `binascii` first. Scope CSV as a separate project.
- Size pickle, decimal, and datetime individually. For pickle, measure encode
  and decode separately and verify round trips across both interpreters.
- Decide which common workloads must meet the 0.95x release floor. Report
  the full stdlib suite either way. A universal floor requires work on
  additional stand-ins and native hot paths, including collections,
  itertools, Unicode normalization, regex, and asyncio.

## Core runtime and release checks

- Profile allocation-heavy instances. Measure generation-2 scan frequency,
  scaling with live-object count, pause time, and peak RSS before changing
  GC scheduling. Compare CPython's long-lived-object heuristic. Keep shared-key
  instance dictionaries, weakref table changes, and the bytearray snapshot
  refactor as separate projects if profiling warrants them.
- Run the normal and diagnostic gates on the release candidate. Exercise
  native source and CPython bytecode, and run the free-threaded tests with
  normal locking and with the Helgrind build's fallback path.
