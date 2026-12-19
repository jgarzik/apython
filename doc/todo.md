# Before 1.0

## Known defects

Each was reproduced against CPython 3.12.12 unless marked otherwise. Delete an
entry in the commit that fixes it and adds its test.

### Missing names

- Modules: `_zoneinfo`, `ossaudiodev`.
- Reflected `datetime.timedelta` methods: `__rdivmod__`, `__rfloordiv__`,
  `__rmod__`, `__rtruediv__`.
- Members readable on an instance but absent from its type, so `inspect` and
  `mock` cannot see them: `SystemExit.code`, `ImportError.msg`,
  `os.DirEntry.path`, `decimal.Context` fields,
  `zlib._ZlibDecompressor`, `pyexpat.XMLParserType`, `unicodedata.UCD`,
  `itertools.islice.__next__`, `NotImplementedType.__bool__`, and
  `threading.ExceptHookArgs` structseq fields.

### Type dictionaries

- A static type's own descriptor beats the metatype's: `types.FunctionType.__module__`
  and `property.__doc__` answer a getset descriptor, not a string.
- `object.__subclasses__()` leaves out the static types that no Python code
  has subclassed or named, such as `types.FunctionType`.
- Fields that CPython keeps in member descriptors are getset descriptors on
  exceptions, `code`, `function`, `method`, `property`, `super`, `type`, the
  descriptor types, the union and alias types and the structseqs.
- `__new__` in a static type's dictionary is a `staticmethod`, not a built-in
  function, and is absent from most exceptions, `range`, `reversed` and
  `memoryview`.
- Slot wrappers (`__repr__`, `__eq__` and the orderings, `__hash__`, set
  operations) are absent from `function`, `method`, `code`, `cell`,
  `mappingproxy`, the dict views, the alias types and `SimpleNamespace`.
- `sys.flags` and the other `sys` structseqs have no docstring.

### Python stand-ins that show

- A subclass of `itertools.chain`, `count`, `cycle` or `groupby` cannot
  declare `__dict__` or `__weakref__` in its `__slots__`, and
  `operator.itemgetter` can be subclassed.
- `collections.defaultdict.__doc__` is `None`.

### Argument checks

- Native module functions that take no arguments say `time() takes no
  arguments` where CPython says `time.time() takes no arguments (1 given)`:
  `time`, `sys`, `posix` and others. `_thread.get_ident(1)` is accepted.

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

- **Python stand-ins that need a native module:** `pickle`,
  `datetime`, `decimal`.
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
