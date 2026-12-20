# Before 1.0

## Known defects

Each was reproduced against CPython 3.12.12 unless marked otherwise. Delete an
entry in the commit that fixes it and adds its test.

- **`re`.** `_sre.compile` runs a code list without checking it, which can
  write out of bounds. `re.sub` does not hold the buffer it reads, counts the
  callback's results from 0, and words a replacement of the wrong type its own
  way; a memoryview that is not contiguous is `BufferError`, not `TypeError`.
- **Generators.** `throw(StopIteration)` before the first `send()` becomes
  `RuntimeError`, in coroutines and async generators too.
- **Math.** `math.hypot` of three numbers, `math.lgamma`, `math.log` with a
  base, and `cmath`'s `asinh`, `acosh`, `asin`, `acos`, `sqrt`, `tan` and
  `tanh` can differ in the last place; `factorial`, `perm`, `isclose`, `rect`
  and `nextafter` word some errors their own way.
- **`array`.** The iterator's name, the index errors, and several messages;
  an array made from a list subclass iterates it.
- **`struct`.** `P` takes no negative number; offset and overflow messages.
- **`marshal`.** Nested tuples are not limited; two messages.
- **`decimal`.** `__pow__()` without an argument, and `format()` with a fill
  that has no UTF-8.
- **`_tokenize`, `_sre.template`.** Message and type differences.

## Performance

No case in `tests/run_stdlib_bench.sh` may run below 0.5x of CPython. Run
`FLOOR=0.5 PYTHON=python3.12 tests/run_stdlib_bench.sh`.

## Release checks

- Run the normal and diagnostic gates on the release candidate. Exercise
  native source and CPython bytecode, and run the free-threaded tests with
  normal locking and with the Helgrind build's fallback path.
