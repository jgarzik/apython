# Before 1.0

## Known defects

Each was reproduced against CPython 3.12.12 unless marked otherwise. Delete an
entry in the commit that fixes it and adds its test.

### Wrong results

- Distinct NaN objects are identical: `float("nan") in [float("nan")]` is
  `True`, `[nan1] == [nan2]` is `True`, and a set merges them.
- Negative NaNs lose their sign, and NaNs read through `struct` with the sign
  set lose their payload. `math.copysign(1.0, float("-nan"))` returns `1.0`.
- `sys.getsizeof(array)` ignores the buffer.
- `socket.AddressFamily(1)` prints as `AF_LOCAL`, not `AF_UNIX`.
- A string the compiler folds is not interned: `"ab" + "cd"` in two functions
  gives two objects, where CPython gives one. Threads sharing such a constant
  contend on its refcount and scale worse than one thread.
- `compile()` accepts more than 20 statically nested blocks, where CPython
  raises `SyntaxError: too many statically nested blocks`.

### Missing names

- Modules: `_zoneinfo`, `ossaudiodev`.
- `unicodedata.ucd_3_2_0.name`, `socket.AF_DECnet`, `zlib.__version__`,
  `sys._debugmallocstats`, and the `sys` stack-trampoline functions.
- Reflected `datetime.timedelta` methods: `__rdivmod__`, `__rfloordiv__`,
  `__rmod__`, `__rtruediv__`.
- Members readable on an instance but absent from its type, so `inspect` and
  `mock` cannot see them: `SystemExit.code`, `ImportError.msg`,
  `os.DirEntry.path`, `_csv.Dialect` and `decimal.Context` fields,
  `zlib._ZlibDecompressor`, `pyexpat.XMLParserType`, `unicodedata.UCD`,
  `itertools.islice.__next__`, `NotImplementedType.__bool__`, and
  `threading.ExceptHookArgs` structseq fields.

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

- **Python stand-ins that need a native module:** `pickle`, `csv`,
  `datetime`, `decimal`, `deque`, `OrderedDict`.
- **Native or mixed paths to profile:** `itertools` combinatorics,
  `unicodedata.normalize`, small `hashlib` digests, `subprocess`, `tokenize`,
  `contextvars`, `sqlite3`, `operator` getters, `re.search`, and weak
  reference creation.

## Garbage collection

- Building many live containers costs more than CPython once the collector
  runs: a million tuples, and a million plain instances. With the collector
  off the tuple case is faster than CPython.
- A plain instance uses more than twice CPython's memory. A `__slots__`
  instance uses less.

## Release checks

- Run the normal and diagnostic gates on the release candidate. Exercise
  native source and CPython bytecode, and run the free-threaded tests with
  normal locking and with the Helgrind build's fallback path.
