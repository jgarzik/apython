# CLAUDE.md

Guidance for AI agents working in this repository. Keep this file small; put
durable technical documentation in the project docs below.

## Project

Python 3.12 bytecode VM and self-hosted source compiler in x86-64 NASM assembly
(Linux, free-threaded, no GIL). `stdlib/` is unmodified CPython 3.12 `Lib/`;
`lib/` follows it on `sys.path` and holds stand-ins for C extension modules.
**Never edit `stdlib/`; re-vendor it with `tools/vendor_stdlib.sh`.**

## Read first, on demand

| Doc | Read when |
|-----|-----------|
| [DESIGN.md](DESIGN.md) | Working on the VM, threading, GC, slots, dicts, or compiler, or debugging a subtle runtime trap |
| [doc/asm-style.md](doc/asm-style.md) | Writing or editing any `.asm` or `.inc` file: macro API, alignment, register safety, lint |
| [doc/x86-64.md](doc/x86-64.md) | Tuning hot code: the x86-64-v2 floor, instruction selection, layout, and how to measure a change |
| [doc/valuebox.md](doc/valuebox.md) | Touching the NaN-boxed `Value` representation or integer boxing |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Running gates, diagnostic builds, debugging, adding tests, measuring |
| [doc/roadmap.md](doc/roadmap.md) | Picking work or checking conformance and benchmark gaps |
| [doc/divergences.md](doc/divergences.md) | Checking a difference from CPython 3.12 |

## Verification gates

```bash
make                        # build ./apython and byte-compile the library
make check                  # differential suite, lint.py, probes, selftests
make check-cpython          # curated CPython 3.12 unit tests (.pyc)
make check-source           # differential suite compiled by our compiler (.py)
make check-cpython-source   # CPython corpus compiled by our compiler (.py)
make regen                  # regenerate committed tables (needs CPython 3.12)
```

- **Always run `make check` and `make check-cpython`** before finishing.
- Run `make check-source` and `make check-cpython-source` when touching
  `src/compiler/` or bytecode or runtime behavior.
- A diagnostic flag builds `./apython-<variant>`, not `./apython`. When
  changing exception handling, run
  `make EXC_STRICT=1 && APYTHON=./apython-exc-strict bash tests/run_tests.sh`.
  When changing value boxing, run `./apython --selftest-value` and
  `make INT_STRESS=1 && APYTHON=./apython-int-stress-8 bash tests/run_tests.sh`.
- Remove fixed entries from `tests/known_failures.txt` and raise floor files
  (`--record`) in the commit that earns them.

## Core rules

1. **Eval-loop registers (`src/opcodes/*.asm`).** `rbx` = bytecode IP, `r12` =
   `PyFrame*`, `r13` = value stack top, `r14` = handler scratch, `r15` = pinned
   `ThreadState*`, `ecx` = oparg. Use `*_VM` and `*_LEAF` macros in handlers
   and run `PUBLISH_FRAME` before any `VPOP`, `call`, or `RAISE`.
2. **Errors return.** Only opcode handlers (`src/opcodes/`, `src/eval.asm`) may
   jump to the unwinder (`RAISE`, `raise_exception`, `ERR_*_JUMP`). Everything
   else records an exception and returns its `Fails:` sentinel. Compiler
   passes (`src/compiler/`) use `comp_error()`, never `raise_exception`,
   `SET_EXC`, or `FAIL`.
3. **Register and lock safety.** Never keep a live value in a caller-saved
   register across a `call` or `DECREF*`. Never hold `OBJ_LOCK` across a
   Python callback, a blocking syscall, or a `DECREF` that may reach zero.
4. **Lint and size.** `python3 src/compiler/lint.py` enforces stack alignment,
   callee-saved balance, 32-bit reads of `resd 1` fields, named frame slots,
   `Fails:` checks, lazy publication, and the 128 KB cap on hand-written
   `.asm` files.
5. **Documentation.** Update docs in the commit that changes the code. Delete
   completed items, fixed defects, and resolved divergences; do not mark them
   done or narrate history. Docs carry no counts or line numbers.
