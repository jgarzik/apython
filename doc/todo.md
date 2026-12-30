# Before 1.0

## Known defects

- Shutdown GC crash after `xx_destroy`: `ListAllTests.test_after_destroying`
  passes, then `gc_collect_gen` at `interp_finalize_modules` visits a list
  holding a dangling Value (168). Reproduce: `test__xxsubinterpreters`
  `ListAllTests.test_after_destroying` under gdb, last list is
  `0x7fffb74e3b50` with a live items array.

## Performance

No case in `tests/run_stdlib_bench.sh` may run below 0.5x of CPython. Run
`FLOOR=0.5 PYTHON=python3.12 tests/run_stdlib_bench.sh`.

## Release checks

- Run the normal and diagnostic gates on the release candidate. Exercise
  native source and CPython bytecode, and run the free-threaded tests with
  normal locking and with the Helgrind build's fallback path.
