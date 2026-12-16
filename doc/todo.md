# Before 1.0

## Performance

The pinned stdlib sweep against a local non-PGO CPython 3.12.12 found the
largest gaps in these areas. See [CONTRIBUTING.md](../CONTRIBUTING.md#measuring)
for the benchmark and profiling commands.

- Scope CSV acceleration as a separate project.
- Size decimal and datetime individually.
- Profile pickle encoding first. On a Core Ultra 9 285K pinned to CPU 2,
  3,000 encodes took 1,341 ms and decodes took 590 ms (CPython 3.12.3
  took 12 and 16 ms). Both cross-interpreter reads passed. This focused
  measurement uses a different control from the full sweep above.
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
