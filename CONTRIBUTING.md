# Contributing to apython

Thank you for helping build a Python in assembly. Conformance fixes,
performance work, bug reports with small reproducers, and documentation fixes
are all welcome.

## Where to start

- [README.md](README.md): install dependencies, build, and run.
- [DESIGN.md](DESIGN.md): how the runtime fits together and the invariants it
  rests on.
- [doc/asm-style.md](doc/asm-style.md): required reading before editing any
  `.asm` or `.inc` file.
- [doc/divergences.md](doc/divergences.md): check here before reporting a
  difference from CPython.

## Ground rules

- **Never edit `vendor/libmpdec/`.** It is CPython's copy; re-vendor it with
  `tools/vendor_libmpdec.sh`.
- **Never edit `stdlib/`.** It is CPython's `Lib/`, unmodified. Re-vendor it
  with `tools/vendor_stdlib.sh`; put any needed difference in `lib/` (see
  [lib/README.md](lib/README.md)).
- **Generated tables are committed** so the build never needs Python.
  Regenerate them with `make regen`, which requires CPython 3.12.
- **Reproduce a bug with a test first**, then fix it.
- **Update documentation in the same commit** as the code it describes. State
  the present; delete fixed defects and finished work instead of marking them
  done. Docs carry no file counts, line counts, or line numbers.

## Verification gates

The suites use CPython 3.12 as the oracle and diff observable behavior against
it.

| Command | What it checks | Run when |
|---------|----------------|----------|
| `make check` | `tests/test_*.py` diffed against `python3`, `lint.py`, built-in selftests, stack-alignment and ELF-hardening probes, and malformed-`.pyc`, arity, reentry, raise-leak, and syntax probes | Always |
| `make check-cpython` | Curated CPython unit tests in `tests/cpython/`, run from `.pyc` | Always |
| `make check-source` | The `make check` corpus compiled from `.py` by apython's compiler | Touching `src/compiler/` or bytecode behavior |
| `make check-cpython-source` | The curated CPython corpus compiled from `.py` by apython's compiler | Same |
| `make check-stdlib` | Import ratchet over a CPython `Lib/` checkout | Touching import or built-in modules |
| `make check-pkg` | CPython's package-style test directories (`test_email/`, `test_asyncio/`, ...) | Same |
| `make check-helgrind` | Helgrind race detection over the threading tests | Touching locks, refcounting, or GC |
| `make check-memcheck` | Memcheck over the differential suite and the CPython corpus | Touching refcounting, object layout, or an allocator; before a release |
| `make check-re`, `check-dtoa`, `check-round` | Large differential corpora for regex, float `repr`, and `round` | Touching those engines |

For a per-commit check, `python3 tools/fast_check.py [NAME...]` runs the
`make check` diff over `tests/test_*.py` on a thread pool and caches the
oracle's output, in seconds rather than minutes. It skips the selftests,
lint, and probes, so `make check` still gates a push.

`check-stdlib`, `check-pkg`, and `check-re` read CPython's `Lib/` from
`CPYTHON_LIB` and skip cleanly without it.

Both `-source` targets hand `.py` files to apython's compiler, reaching paths
that a CPython-compiled `.pyc` hides. `check-source` diffs against `python3`;
`check-cpython-source` diffs against the same file run from its `.pyc` under
`./apython`. Neither compares bytecode.

### Adding tests

- Create `tests/test_<feature>.py`; `make check` discovers it. Check that the
  name is not already taken.
- A test listed in `tests/known_failures.txt` is an expected failure, and the
  run fails once it passes. Remove the entry in the commit that fixes it.
- `tests/*_floor.txt` files are ratchets. Raise a floor in the commit that
  earns it by running the matching probe script with `--record`.
- A test with a transcript in `tests/expected/` is compared against that
  transcript instead of CPython. Use this only where CPython cannot serve as
  the oracle (it crashes, or its output legitimately differs), and say why in
  the test header.
- To test an inline cache, call the operation through one helper function
  before and after the mutation. A fresh call site is cold and never reaches
  the specialized handler.

## Diagnostic builds

Each flag builds a separate binary, `./apython-<variant>`, under
`build/<variant>/` and leaves `./apython` untouched. Point the test runner at
it:

```bash
make EXC_STRICT=1 && APYTHON=./apython-exc-strict bash tests/run_tests.sh
```

| Flag | Binary suffix | Effect | Use when |
|------|---------------|--------|----------|
| `EXC_STRICT=1` | `exc-strict` | Traps (`ud2`) when an instruction ends or a frame is entered with a stale pending exception | Changing exception handling |
| `INT_STRESS=1` | `int-stress-8` | Heap-boxes every integer with `\|n\| >= 8`; fails `check-cpython`, which tests small-int identity | Changing value boxing or integer paths |
| `FLOAT_STRESS=1` | `float-stress` | Makes every float a heap object, as only a NaN is otherwise; fails tests of a float's identity or size | Changing value boxing or float paths |
| `NO_INT_FREELIST=1` | `no-int-freelist` | Returns freed heap integers to libc | Running under Valgrind |
| `NO_POOL=1` | `no-pool` | Compiles out the pool allocator | Isolating allocator bugs |
| `POOL_TINY=1` | `pool-tiny` | Shrinks the pool to 1 MiB so programs cross into libc | Changing the allocator |
| `HELGRIND=1` | `helgrind` | Emits Helgrind annotations for futex locks, refcount handoffs, and stop-the-world | Through `make check-helgrind` |
| `NO_COLD_SPLIT=1`, `NO_STACK_CACHE=1`, `NO_THREADED_IC=1` | | Disable the hot/cold code split, the cached top of stack, or threaded inline caches | A/B measurement |

Combined flags join their suffixes in `Makefile` order. Run
`./apython --selftest-value` as well after changing value boxing.

## Debugging

```bash
./apython --dis '1 + 2 * 3'                    # disassemble an expression
./apython --dis -x 'def f(x): return x + 1'    # disassemble statements
./apython -t script.py                         # trace dispatched opcodes
./apython --selftest-value      # NaN-box encode/decode boundaries
./apython --selftest-compile    # compiler encoders
./apython --selftest-alloc      # pool allocator
./apython --selftest-sync       # futex locks, biased refcounts, stop-the-world
```

- **GDB.** The binary carries DWARF and frame pointers:
  `gdb --args ./apython script.py` gives function names, backtraces, and
  `.asm` source stepping.
- **Valgrind.** Disable both free lists so a freed block returns to libc and a
  use-after-free is visible:

  ```bash
  make NO_INT_FREELIST=1
  APYTHON_MALLOC=libc valgrind ./apython-no-int-freelist script.py
  ```

  `python3 tools/memcheck.py FILE...` does this for many programs at once.

  A green `make check` is not evidence of memory safety; Valgrind finds
  refcount bugs the differential suite cannot see.
- **An error inside a stand-in.** Tracebacks leave out the files right in
  `lib/`, as CPython's leave out C. Set `APYTHON_STANDIN_FRAMES=1` to see them.
- **Layout-sensitive crashes.** A crash that vanishes under a debugger or a
  small edit usually depends on heap or data layout. Compare builds from
  worktree paths of equal length.

## Measuring

Conformance and benchmark figures come from these tools:

- **Conformance.** `make conformance` runs CPython's test files and packages
  under both interpreters and scores them by matched test ID. Set
  `CPYTHON_LIB` to a CPython `Lib/` and `CPYTHON_BIN` to a control `python`
  built from the same release as `stdlib/VENDORED`. Pass module names to
  `python3 tests/conformance.py` for a focused run and `--output <dir>` to
  keep logs. `tests/conformance_scope.txt` defines mission scope.
  `make rc-sweep` and `make rc-sweep-control` run the older aggregate sweep,
  which counts differently from the matched-ID report.
- **Benchmarks.** `tests/run_core_bench.sh`, `tests/run_macro_bench.sh`, the
  per-type `tests/run_<type>_bench.sh` scripts, and
  `tests/run_thread_bench.sh` time apython against CPython on the same
  `.pyc`, after checking that both produce the same output.
  `tests/run_stdlib_bench.sh` times standard-library work in-process, one
  case per process, pinned to one core, and exits nonzero when a case falls
  below `FLOOR` (0.95x of CPython). Run
  `PYTHON=python3.12 tests/run_stdlib_bench.sh pickle_encode pickle_decode pickle_roundtrip`
  to isolate serialization costs. Before timing any pickle case, the runner
  checks that each interpreter can decode the other's default-protocol
  output and recover the original value.
- **A/B of two builds.** `tools/ab_bench.py` times two binaries interleaved
  on one pinned core, and `tools/hot_ir.py` turns callgrind output into
  per-function and per-instruction counts.
  [doc/x86-64.md](doc/x86-64.md#measuring-a-change) describes the method.
- **Measurement traps.** Put hot loops inside a function. Run a padding
  control before believing a small delta, because code and data layout
  alone move microbenchmarks.

## Releasing

1. Set the three version fields in `Makefile`. Run `make package` with
   the default build in a clean checkout. It stages `make install`, tests
   the extracted interpreter and a new virtual environment outside the
   checkout, and writes a Linux x86-64 tarball and `SHA256SUMS` in
   `build/dist/`. The binary uses the system shared libraries.
2. After CI passes and the changes land on main, prepare a notes file with
   the release title on the first line, a blank line, then the Markdown
   release notes. Tag the reviewed commit with the matching version, for
   example `git tag -a v0.9.2 --cleanup=verbatim -F NOTES <commit>`.
3. `git push origin v0.9.2` triggers publication. CI reruns the normal and
   diagnostic gates on the tag. The release job verifies the version,
   checksum and annotated tag, attests the archive and checksum file, and
   publishes them to GitHub Releases using the tag title and notes.

The release runner uses Ubuntu 24.04. To check a download, put both files
in one directory and run `sha256sum -c SHA256SUMS`. Verify provenance with
`gh attestation verify apython-0.9.2-linux-x86_64.tar.gz --repo jgarzik/apython`.
