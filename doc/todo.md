# Before 1.0

## Known defects

Each was reproduced against CPython 3.12.12 unless marked otherwise. Delete an
entry in the commit that fixes it and adds its test.

### Missing names

- Modules: `ossaudiodev`.
- The type `builtin_method`, which is what CPython binds a C method that asked
  for its defining class as, `re.compile("").match` for one. Here it is a
  `builtin_function_or_method`.
- Members readable on an instance but absent from its type, so `inspect` and
  `mock` cannot see them: `SystemExit.code`, `ImportError.msg`,
  `os.DirEntry.path`, `zlib._ZlibDecompressor`, `pyexpat.XMLParserType`,
  `unicodedata.UCD`, `NotImplementedType.__bool__`, and
  `threading.ExceptHookArgs` structseq fields.

### Type dictionaries

- Fields that CPython keeps in member descriptors are getset descriptors on
  exceptions, `code`, `function`, `method`, `property`, `super`, `type`, the
  built-in method types, the union and alias types and the structseqs.
- `__new__` in a static type's dictionary is a `staticmethod`, not a built-in
  function, and is absent from most exceptions, `range`, `reversed` and
  `memoryview`.
- Slot wrappers (`__repr__`, `__eq__` and the orderings, `__hash__`, set
  operations) are absent from `function`, `method`, `code`, `cell`,
  `mappingproxy`, the dict views, the alias types and `SimpleNamespace`.
- `sys.flags` and the other `sys` structseqs have no docstring, and member
  descriptors (`slice.start`, `timedelta.days`, `re.Pattern.flags`) have none
  either.

### Python stand-ins that show

- `collections.defaultdict.__doc__` is `None`.

### Argument checks

- `sys.excepthook` accepts any number of arguments.
- Functions written in Python in `lib/` that stand in for native ones word a
  wrong argument count as a Python function does: `_io.open_code`,
  `signal.getsignal`, `time.strptime`, the `_hashlib` constructors.

### Memory

- Running out through many small objects ends the process where CPython raises
  `MemoryError`: `ap_malloc` cannot fail (DESIGN.md, "Memory management").
- A fresh process reserves 1 GiB of address space for its allocator, so it
  needs a larger `RLIMIT_AS` than CPython does.
- An int shift past the largest int we can hold raises `OverflowError` where
  CPython raises `MemoryError` or succeeds (`1 << 2**34`).

### Cause not yet known

- `test_zipfile` `PyZipFileTests.test_write_pyfile_bad_syntax` failed once in
  a parallel sweep (empty output where `SyntaxError` was expected) and passed
  three runs alone.

### Conformance scope

- `tests/conformance_scope.txt` excludes tests that have nothing to do with
  the C API or subinterpreters, the two areas outside the goal. Remove rules
  whose tests pass, and fix the rest. Tests that assert CPython's exact object
  sizes or bytecode offsets may stay excluded.

## Performance

No case in `tests/run_stdlib_bench.sh` may run below 0.5x of CPython. Run
`FLOOR=0.5 PYTHON=python3.12 tests/run_stdlib_bench.sh`. Below it today, by
the work each needs:

- **Native or mixed paths to profile:** `unicodedata.normalize`, small
  `hashlib` digests, `subprocess`, `tokenize`, and `sqlite3`.
- **The collector:** `itertools` combinatorics, half of whose time goes to
  collections while the results pile up.

## Garbage collection

- Building many live containers costs more than CPython once the collector
  runs: a million tuples, and a million plain instances. With the collector
  off the tuple case is faster than CPython.
- `exec("def f(): return 0", {})` in a loop makes cyclic garbage and never
  starts an automatic collection, so memory grows until `gc.collect()`; some
  frees are counted that were never counted as allocations.
- A plain instance uses more than twice CPython's memory. A `__slots__`
  instance uses less.

## Release checks

- Run the normal and diagnostic gates on the release candidate. Exercise
  native source and CPython bytecode, and run the free-threaded tests with
  normal locking and with the Helgrind build's fallback path.
