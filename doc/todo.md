# Before 1.0

## Known defects

Each was reproduced against CPython 3.12.12 unless marked otherwise. Delete an
entry in the commit that fixes it and adds its test.

### Cause not yet known

- `test_zipfile` `PyZipFileTests.test_write_pyfile_bad_syntax` failed once in
  a parallel sweep (empty output where `SyntaxError` was expected) and passed
  three runs alone.

## Performance

No case in `tests/run_stdlib_bench.sh` may run below 0.5x of CPython. Run
`FLOOR=0.5 PYTHON=python3.12 tests/run_stdlib_bench.sh`.

## Release checks

- Run the normal and diagnostic gates on the release candidate. Exercise
  native source and CPython bytecode, and run the free-threaded tests with
  normal locking and with the Helgrind build's fallback path.
