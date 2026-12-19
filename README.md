# apython

A Python 3.12 interpreter and source compiler written in x86-64 NASM assembly
for Linux. It runs free-threaded (no GIL) and outperforms CPython without a
JIT.

## Why apython

apython executes Python 3.12 with no CPython runtime, no JIT, and no C
interpreter underneath. The bytecode dispatch loop, value representation, type
system, cycle collector, regex engine, source compiler, and async event loop
are hand-written assembly, built to remove interpreter overhead on x86-64.

It compiles `.py` source with its own compiler, runs CPython `.pyc` files
directly, and ships CPython 3.12's standard library unmodified (`stdlib/`).

Measured against CPython 3.12, apython runs about 2.5x faster on its core
benchmark suite and 1.85x faster on macro, and passes over 99% of CPython's
own test suite within mission scope (over 96% of the full suite). See
[doc/divergences.md](doc/divergences.md) for the scope boundaries and known
differences.

### Goals

- A complete Python 3.12 for Linux x86-64, judged against CPython's own tests.
- Run CPython's standard library unmodified.
- Parallel bytecode execution across cores with no GIL.
- Performance at or above CPython's, with no JIT.

### Non-goals

- The CPython C API and loading native `.so` extension modules. C libraries
  are reached through `ctypes` or built-in modules.
- Operating systems or architectures other than Linux x86-64.
- Matching CPython's internal object layout, bytecode offsets, or build
  tooling.

[doc/divergences.md](doc/divergences.md) lists the scope boundaries and every
known behavioral difference.

## Highlights

- **NaN-boxed 64-bit values.** One machine word per Python value: raw heap
  pointers, offset-encoded floats, and 51-bit immediate integers with no
  allocation or refcounting. Larger integers use native limb arithmetic and
  `libgmp`. See [doc/valuebox.md](doc/valuebox.md).
- **Direct-threaded bytecode VM.** Inline caches, superinstructions, a
  register-cached top of stack, and a size-class pool allocator.
- **Self-hosted compiler.** Tokenizer, Pratt parser, symbol table, code
  generator, and assembler in assembly drive `./apython script.py`,
  `compile()`, `eval()`, `exec()`, and source imports.
- **Free-threaded runtime.** pthreads run bytecode in parallel with biased
  reference counting, futex leaf locks, and a stop-the-world cycle collector.
- **CPython's standard library.** Unmodified `Lib/`, backed by assembly
  built-in modules and thin Python stand-ins over system libraries for TLS,
  compression, XML, SQLite, and FFI. `venv` and `pip` work.
- **Native async I/O.** An `io_uring`/`epoll` `asyncio` event loop over direct
  Linux syscalls.
- **Debuggable.** DWARF symbols and frame pointers give GDB function names,
  backtraces, and `.asm` source stepping. `tracemalloc`, `faulthandler`,
  `sys.settrace`, and `sys.monitoring` work.

## Requirements

apython runs on Linux x86-64 and needs a CPU at the **x86-64-v2**
microarchitecture level of the x86-64 psABI. It probes nothing at run time:
every instruction in the binary is assumed present.

| Level | Adds | apython |
|-------|------|---------|
| baseline | CMOV, CX8, FPU, FXSR, MMX, SSE, SSE2, SYSCALL | Required |
| **x86-64-v2** | CMPXCHG16B, LAHF/SAHF, POPCNT, SSE3, SSSE3, SSE4.1, SSE4.2 | **Required** |
| x86-64-v3 | AVX, AVX2, BMI1, BMI2, F16C, FMA, LZCNT, MOVBE | Never used |
| x86-64-v4 | AVX-512 | Never used |

- **CPUs that qualify.** Intel Nehalem (2008) and later Core processors,
  Silvermont and later Atom cores, AMD Bulldozer and Jaguar (2011) and later,
  and every Zen. Core 2, K8, and K10 do not.
- **Virtual machines.** QEMU's default `qemu64` and `kvm64` models expose
  only the baseline. Select `Nehalem` or newer, a `x86-64-v2` model where the
  hypervisor defines one, or `host`.
- **Check a machine.** `/lib64/ld-linux-x86-64.so.2 --help` lists the levels
  glibc detects.

[doc/x86-64.md](doc/x86-64.md) covers the x86-64-v2 target policy,
instruction-selection rules, and how changes are measured.

## Quick start

### Dependencies

On Debian or Ubuntu:

```bash
sudo apt-get update
sudo apt-get install -y nasm cpio gcc libgmp-dev zlib1g-dev libbz2-dev \
  liblzma-dev libssl-dev libexpat1-dev libffi-dev libsqlite3-dev \
  libgdbm-dev libgdbm-compat-dev uuid-dev libcrypt-dev libncurses-dev \
  python3.12
```

The libraries match `LDFLAGS` in the [Makefile](Makefile) and the package list
in [.github/workflows/ci.yml](.github/workflows/ci.yml). Building needs no
Python; `python3.12` is the oracle for the test suites.

### Build and run

```bash
make                    # build ./apython and byte-compile the library
./apython script.py
./apython -c 'print(sum(range(1000)))'
./apython -m http.server 8000
./apython               # interactive session

# Run CPython 3.12 bytecode directly
python3.12 -m py_compile script.py
./apython __pycache__/script.cpython-312.pyc
```

### Install

```bash
make install                          # installs under /usr/local/apython
make install PREFIX=$HOME/.local/apy  # or choose a prefix
make install DESTDIR=/tmp/stage       # staged packaging install
export PATH="/usr/local/apython/bin:$PATH"
apython -m venv myenv
make uninstall                        # removes installed binary and stdlib
```

The install uses CPython's directory layout (`bin/`, `lib/python3.12/`,
`lib-dynload/`, `site-packages/`), so `site`, `sysconfig`, `venv`, and `pip`
resolve paths normally. The default prefix keeps it apart from a system
CPython; add `PREFIX/bin` to `PATH` (or invoke it by full path) to run
`apython` directly.

### Develop

```bash
make check                        # differential tests, lint, binary probes
make check-cpython                # curated CPython 3.12 unit tests
gdb --args ./apython script.py    # symbols, backtraces, .asm stepping
```

[CONTRIBUTING.md](CONTRIBUTING.md) covers the full gate list, diagnostic
builds, and debugging.

## Documentation

| Document | Contents |
|----------|----------|
| [DESIGN.md](DESIGN.md) | Architecture: eval loop, free-threaded runtime, error and slot contracts, compiler pipeline, invariants |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Developer setup, test gates, diagnostic builds, debugging, measurement |
| [doc/asm-style.md](doc/asm-style.md) | How to write assembly here: macro API, conventions, and `lint.py` rules |
| [doc/valuebox.md](doc/valuebox.md) | The 64-bit NaN-boxed `Value` encoding and integer boxing |
| [doc/x86-64.md](doc/x86-64.md) | The x86-64-v2 floor, instruction-selection rules, and measured tuning results |
| [doc/divergences.md](doc/divergences.md) | Scope boundaries and differences from CPython 3.12 |
| [lib/README.md](lib/README.md) | Stand-ins for CPython's C modules and license provenance |

## License

apython is licensed under the MIT License; see [LICENSE](LICENSE).

The vendored CPython standard library (`stdlib/`) and CPython-derived files in
`lib/` are covered by the Python Software Foundation License; see
[lib/LICENSE.python](lib/LICENSE.python) and [lib/README.md](lib/README.md).
`vendor/libmpdec/`, the arithmetic under `decimal`, is under the BSD license at
the head of each of its files.
