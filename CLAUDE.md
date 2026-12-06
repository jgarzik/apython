# CLAUDE.md

Guidance for AI agents working in this repository. Keep this file small; put
durable technical documentation in the project docs below.

## Project

Python 3.12 bytecode VM and self-hosted source compiler in x86-64 NASM assembly
(Linux, free-threaded / no GIL). `stdlib/` is unmodified CPython 3.12 `Lib/`
(`tools/vendor_stdlib.sh`); `lib/` sits *after* `stdlib/` on `sys.path` for C
extension stand-ins. **Never edit `stdlib/`; re-vendor it.**

## Read First (On Demand)

| Doc | Read when |
|-----|-----------|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Working on the VM, threading/GC, slots/dicts, compiler, source layout, or debugging subtle runtime traps |
| [STYLE.md](STYLE.md) | Writing or editing any `.asm` / `.inc` file (macros, alignment, register safety, `lint.py` rules) |
| [valuebox.md](valuebox.md) | Touching the 64-bit NaN-boxed `Value` representation or integer boxing |
| [ROADMAP.md](ROADMAP.md) | Picking work or checking conformance/benchmark gaps and open defects |
| [DIVERGENCES.md](DIVERGENCES.md) | Checking intentional CPython 3.12 differences |
| [README.md](README.md) | Build dependencies, diagnostic `make` flags, GDB, and Valgrind setup |

## Verification Gates

```bash
make                        # build ./apython (and compile stdlib bytecode)
make check                  # differential suite + lint.py + probes + selftests
make check-cpython          # CPython 3.12 stdlib unit tests (.pyc)
make check-source           # differential suite compiled by our compiler (.py)
make check-cpython-source   # CPython corpus compiled by our compiler (.py)
make regen                  # regenerate committed compiler/Unicode tables (needs CPython 3.12)
```

- **Always run `make check` and `make check-cpython`** before finishing.
- Run `make check-source` and `make check-cpython-source` when touching
  `src/compiler/` or bytecode/runtime behavior.
- Run `make EXC_STRICT=1 && bash tests/run_tests.sh` when changing exception
  handling; run `./apython --selftest-value` and `make INT_STRESS=1 && bash
  tests/run_tests.sh` when changing value boxing.
- Remove fixed entries from `tests/known_failures.txt` and raise floor files
  (`--record`) in the commit that earns them.

## Core Non-Negotiable Rules

1. **Eval-loop registers (`src/opcodes/*.asm`):** `rbx` = bytecode IP, `r12` =
   `PyFrame*`, `r13` = value stack top, `r14` = handler scratch, `r15` = pinned
   `ThreadState*`, `ecx` = oparg. Use `*_VM` / `*_LEAF` macros in handlers and
   call `PUBLISH_FRAME` before any `VPOP`, `call`, or `RAISE` (lazily published;
   enforced by `lint.py`).
2. **Errors return:** Only opcode handlers (`src/opcodes/`, `src/eval.asm`) may
   jump to the unwinder (`RAISE`, `raise_exception`, `ERR_*_JUMP`). Everywhere
   else records an exception and returns its `Fails:` sentinel. Never call
   `raise_exception`, `SET_EXC`, or `FAIL` from `src/compiler/` passes — use
   `comp_error()`.
3. **Register & lock safety:** Never keep live values in caller-saved registers
   across `call` or `DECREF*`. Never hold `OBJ_LOCK` across Python callbacks,
   blocking syscalls, or any `DECREF` that may hit zero.
4. **Lint & size invariants:** `python3 src/compiler/lint.py` enforces ABI
   alignment, callee-saved balance, 32-bit reads of `resd 1` fields, named
   frame-offset `equ`s, `Fails:` checks, lazy publish, and the 128 KB cap on
   hand-written `.asm` files.
5. **Documentation policy:** Delete completed items, fixed defects, and resolved
   divergences from docs rather than marking them done or writing historical
   notes. Git history is the changelog.
