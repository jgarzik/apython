# Assembly Style Guide

Rules, APIs, and conventions for writing x86-64 NASM in this codebase. Read
[ARCHITECTURE.md](ARCHITECTURE.md) first for architecture context (register
convention, free-threaded runtime, struct layouts, runtime contracts).

This guide covers all of `src/`, including `src/compiler/`. Where
`src/compiler/` differs, the difference is called out under
[`src/compiler/` differs](#srccompiler-differs).

## What Is Mechanically Enforced

NASM enables every warning class (`-w+all`) and makes each one a hard build
error (`-w+error`), except `label-redef`, which stays non-fatal because NASM
2.16.01 misfires on repeated `extern` lines inside macro expansions.
The `reloc` classes are off: NASM 3.x raises them for every reference to
another section, RIP-relative or absolute, which in ELF are ordinary
relocations. The link
uses `-z noexecstack` and `--fatal-warnings`, and `tests/binary_probe.py`
(in `make check`) checks the linked binary: non-executable stack, RELRO, no
text relocations, a `.note.GNU-stack` in every object, and a sized `FUNC`
symbol for every `DEF_FUNC*`. Because NASM has no type system or ABI model, it still cannot catch 4-byte/8-byte
field mismatches, misaligned frames, clobbered callee-saved registers, or
unchecked error returns. `src/compiler/lint.py` enforces these statically and
runs inside `make check`.

### Tree-Wide Checks (all hand-written `.asm` files)

| Rule | Check | Severity |
|------|-------|----------|
| A `resd 1` field is read into a **32-bit** register | `check_field_widths` | error |
| No `DEF_FUNC*` while a data section is current | `check_section` | error |
| Use `alignb`, never `align`, inside `section .bss` | `check_bss_align` | error |
| Every global reference is `[rel sym]`, never a bare `[sym]` | `check_rel` | error |
| Every `END_FUNC` has a matching `DEF_FUNC*`, and vice versa | `check_markers` | error |
| A `global X` has a definition of `X` in the same file | `check_exports` | error |
| No raw `[rbp +- N]`; frame slots carry named `equ` constants | `check_frame_offsets` | error |
| Heavy separators are `;; ` and 76 `=`, 79 columns | `check_separators` | error |
| No hand-written `.asm` file over 128 KB (`131,072` bytes) | `check_file_size` | error |
| No tabs; `DEF_FUNC`/`END_FUNC` flush at column 0 | `check_text` | error |
| Every `.inc` has an include guard named for the file, echoed on `%endif` | `check_guards` | error |
| Static `PyTypeObject` tables match `PyTypeObject`'s exact qword count | `check_type_tables` | error |
| Macro-emitted `PyTypeObject` tables match `PyTypeObject`'s exact qword count | `check_macro_type_tables` | error |
| `(frame + 8*pushes + extra sub rsp) % 16 == 0` in any non-handler function with a call | `check_alignment` | error |
| Opcode handlers are 16-byte aligned at every `call` (entered aligned via `jmp`) | `check_handler_alignment` | error |
| Shorter encodings (`xor`, 32-bit `mov`, `test`, `mov r32, r32`) unless `; lint: flags` | `check_encoding` | error |
| Compile-time integer Values use `V_INT(n)` (within `[-2^50, 2^50)`), not `V_PACK_I64` | `check_const_value` | error |
| `slot_table` rows in `src/slots.asm` targeting the same slot are adjacent | `check_slot_table` | error |
| Outside `src/opcodes/` and `src/eval.asm`, no jump-style raises (`RAISE`, `raise_exception`, `ERR_*_JUMP`, `PUBLISH_SP_VM`); compiler passes only call `comp_error` | `check_raise_wall` | error |
| Every `call` to a function with `Fails:` in its docblock is checked within 3 insns (`ERR_*`) or annotated `; err: <reason>` | `check_must_check` | error |
| A tail `jmp` to another global function comes from `DEF_FUNC_BARE` or after `leave` (unless target is in `NORETURN`) | `check_tailjumps` | error |
| Every `ret` restores an exact mirror of the entry callee-saved pushes (`; lint: callee-saved` to opt out) | `check_callee_saved` | error |
| `rbx`, `r12`-`r15` are never written without being saved first (except opcode handlers / `; lint: callee-saved`) | `check_saved_writes` | error |
| Every opcode handler that `VPOP`s and `RAISE`s balances refcount cleanup against `PyFrame.disp_sp` | `check_unwind_balance` | ratchet |
| Every function has a `;;` docblock containing a `->` signature line | `check_docblocks` | error |
| No legacy split-value `(payload, tag)` macros (`V_PACK`, `V_UNPACK`, `*_VAL`, etc.) or `TAG_*` constants in `.asm` or `.inc` | `check_no_split_value` | error |
| No opcode handler writes pinned `r15` (`ThreadState*`); no non-handler invokes `*_VM` / `*_LEAF` / `LOAD_CO_NAMES` or reads `[r15 + ThreadState.*]` without setting `r15` | `check_handler_vm_regs` | error |
| `DISPATCH` never writes `disp_ip`/`disp_sp`; `eval_hook_thunk` and every non-leaf handler execute `PUBLISH_FRAME` (or `CHECK_EVAL_SIGNALS`) before any `call`/`RAISE`/`ERR_*_JUMP`/`*_VM` decref | `check_lazy_publish` | error |
| Functions with `;; ABI: leaf` / `;; ABI: preserve` and optional `;; Clobbers:` obey their frameless, call, and register-preservation contracts | `check_abi_contracts` | error |
| Every `%macro` / `%define` in a header has a user somewhere in `src/` | `check_unused_macros` | error |
| No explicit `ASM_INIT` in an `.asm` (`macros.inc` runs it); write `section .text` | `check_asm_init` | error |
| No instruction in a `.text*` section outside a `DEF_FUNC*`/`END_FUNC` pair: code there has no symbol size, so no rule or probe judges it | `check_orphan_code` | error |
| No unnamed local label straight after an unconditional `jmp`/`ret`/`RAISE`/`DISPATCH`: it heads dead code | `check_unreachable_labels` | error |
| Syscall numbers come from `syscall.inc`: no local `SYS_* equ`, no bare number loaded for `syscall` | `check_syscall_numbers` | error |
| `LOAD_NONE`, `RET_NONE`/`TRUE`/`FALSE`, `RET_NULL` and `ERR_NULL` are written as macros, not their expansions | `check_hand_inlined` | error |
| A function no other file names is `DEF_FUNC_LOCAL` / `DEF_FUNC_BARE_LOCAL` (or `; lint: exported`) | `check_narrow_exports` | error |
| A `.bss` / `.data` / `.rodata` label is referenced somewhere outside its own definition | `check_dead_data_symbols` | error |
| No pre-NaN-box vocabulary (`TAG_*`, "edx = tag", "fat value", "result tag") in code or comments | `check_dead_vocab` | error |
| No duplicate unconditional `extern` of one name within a file | `check_duplicate_externs` | error |
| A published `PyIntObject` is never the destination of a mutating `__gmpz_*` call | `check_gmp_immutability` | error |
| Object `struc`s open with `OB_HEAD`, never the five header fields pasted | `check_no_raw_ob_head` | error |
| A `;; Returns: <kind>` docblock line names a known kind | `check_returns_contract` | error |
| A write to a published type's `tp_flags` is `lock`-prefixed | `check_tp_flags_writes` | error |
| Every check lint runs has a row in this table, and every row names one | `check_style_table` | error |

Lint's reach depends on structure: `DEF_FUNC*` and `END_FUNC` must sit flush at
column 0, and every function must have a matching `END_FUNC`.

## File Structure

Order within every `.asm` file:

1. Header comment — what the file owns and the invariants it maintains
2. `%include` directives in dependency order (`macros.inc` first)
3. `extern` declarations, grouped by category, one blank line between groups
4. `section .text`
5. Function definitions, each preceded by its docblock and frame-layout `equ` block
6. `section .data` / `.rodata` / `.bss`

```nasm
; frobnicate.asm - Frobnication subsystem for apython
;
; Every frobnicator leaves exactly one Value on the stack.

%include "macros.inc"
%include "object.inc"

extern ap_malloc
extern str_from_cstr

extern set_exception
extern exc_TypeError_type

section .text
```

In `src/compiler/`, `compiler.inc` is the last include. `macros.inc` runs
`ASM_INIT` itself; no file invokes it again.

Two accepted relaxations:

- **`extern` next to first use:** Declaring an `extern` immediately above the
  function that needs it is fine in large files; keep file-wide dependencies at
  the top.
- **Interleaved data:** A function may be followed by its `.rodata`/`.data` and
  then more code, provided an explicit `section .text` precedes the next
  function.

## Opcode Handler Files

Repeat the register convention comment block at the top of every
`src/opcodes/*.asm` file:

```nasm
; Register convention (callee-saved, preserved across handlers):
;   rbx = bytecode instruction pointer (current position in co_code[])
;   r12 = current frame pointer (PyFrame*)
;   r13 = value stack top pointer (Value[], one 64-bit word per slot)
;   r14 = free callee-saved scratch for handlers
;   r15 = current ThreadState* (pinned across eval loop; enforced by lint.py)
;
; co_names / co_consts are read from ThreadState through r15 (LOAD_CO_NAMES /
; [r15 + ThreadState.eval_co_consts]); use *_VM refcount macros in handlers.
; ecx = opcode argument on entry (set by eval_dispatch)
; rbx has already been advanced past the 2-byte instruction word.
```

## Inline Caches

Specialized handlers rewrite the opcode byte in the running bytecode buffer and
deopt by writing the generic opcode byte back.

- **Check descriptors per name, not per class.** `TYPE_FLAG_MRO_HAS_DATA_DESCR`
  is only a cheap negative pre-filter; install sites query `type_lookup_cached`
  and `attr_may_be_data_descr` for the specific attribute name and guard hits
  with the type version.
- **Back off sites that cannot hit.** A site whose guard can never succeed
  (such as `STORE_ATTR` on a fresh instance dict in `__init__`) uses a backoff
  counter in a CACHE word so it does not thrash specialize/deopt on every call.
  Do not add backoff to polymorphic sites that hit in streaks (such as
  `LOAD_ATTR`); measure on the macro benchmark suite.
- **Verify specialization fires.** Confirm under GDB that a new specialized
  handler is entered and that the generic path stops executing on the target
  workload.
- **Direct frame push in hot handlers.** Handlers like `op_call_py_exact` and
  `LOAD_ATTR_PROPERTY` may allocate/run/free a `PyFrame` directly only after
  checking at hit time that the callee is exact `func_type`, arity matches, and
  none of `CO_VARARGS`, `CO_VARKEYWORDS`, `CO_GENERATOR`, `CO_COROUTINE`, or
  `CO_ASYNC_GENERATOR` are set (read from `f.__code__` on every hit since
  `__code__` is mutable).
- **Test caches across repeated calls to the same site.** Put the operation in
  a helper function and invoke it before and after mutating the class so the
  warm specialized site is actually exercised.

## Naming

| Kind | Convention | Examples |
|------|-----------|----------|
| Global functions | `snake_case` | `type_call`, `str_from_cstr` |
| Local labels | `.dot_prefixed` | `.fail`, `.done`, `.not_found` |
| Constants / `equ` | `UPPER_SNAKE` | `V_INT_LO`, `OBJ_HEADER_SIZE` |
| Frame-layout `equ` | `XX_FIELD` (2-3 char prefix + field) | `CL_NARGS`, `LA_OBJ` |
| Macros | `UPPER_SNAKE` | `VPUSH`, `DECREF_REG`, `DEF_FUNC` |
| Struct fields | `.dot_prefixed` | `.ob_type`, `.tp_call` |

Use descriptive local labels (`.check_overflow`, not `.L1`). Standard exits are
`.fail`, `.done`, and `.ret`. Prefixing local labels with function initials
(`.dl_probe`, `.dl_miss`) is optional and improves GDB disassembly readability;
be consistent within a file.

## Function Definitions

Always use `DEF_FUNC*` / `END_FUNC`. Never write raw `global` + bare label for
functions — the macros emit ELF `STT_FUNC` size metadata required by GDB and
scanned by `lint.py`.

```nasm
;; ============================================================================
;; func_name(rdi = arg, rsi = arg) -> rax = result Value, or 0 on error
;; Fails: 0
;; Brief description of behavior and invariants.
;; ============================================================================
FN_ARG   equ 8
FN_FRAME equ 24             ; + 1 push = 32, 16-aligned
DEF_FUNC func_name, FN_FRAME
    push rbx
    ; ...
    pop rbx
    leave
    ret
END_FUNC func_name
```

### Six Function Forms

| Macro | Emits | Use when |
|-------|-------|----------|
| `DEF_FUNC name` | `global` + `push rbp` / `mov rbp, rsp` | Function another file calls |
| `DEF_FUNC name, N` | Same + `sub rsp, N` | The same, with `N` bytes of locals |
| `DEF_FUNC_BARE name` | `global` + label, no prologue | Opcode handler, hot leaf without calls, or tail-jumping wrapper another file names |
| `DEF_FUNC_LOCAL name` | `static` + prologue | File-local helper |
| `DEF_FUNC_LOCAL name, N` | Same + `sub rsp, N` | File-local helper with `N` bytes of locals |
| `DEF_FUNC_BARE_LOCAL name` | `static` + label, no prologue | File-local bare helper |

Every form emits a sized `FUNC` symbol (`global` or NASM's `static`), so GDB,
perf and the probes see each function's bounds. A function no other file
names is `_LOCAL` (`check_narrow_exports`); one that a header macro declares
`extern` on the file's behalf stays global with `; lint: exported` on its
DEF line. `END_FUNC name` must match the opening symbol name.

### Rules for `DEF_FUNC_BARE` and Tail Calls

- **No calls from a bare leaf unless it aligns `rsp` explicitly.** Macros such
  as `DECREF_V`, `VISIT_V`, `VISIT_PTR`, `MRO_NEXT`,
  `V_PACK_I64`, `OBJ_LOCK`, `OBJ_UNLOCK`, and `SET_EXC` all contain `call`. A
  normal bare function enters with `rsp % 16 == 8`, so calling from one without
  an odd push or `sub rsp, 8` violates SysV alignment.
- **No external labels sharing a deleted frame.** Verify nothing outside
  `END_FUNC` jumps into a function's `leave; ret` before removing its prologue.
- **Frame pointers aid debugging.** Unwinding is frame-pointer-based, so a bare
  leaf hides its immediate caller in `bt`. Use `DEF_FUNC_BARE` for opcode
  handlers, tail-call wrappers, and measured hot leaves.
- **Tail `jmp` to another global function.** Prefer `DEF_FUNC_BARE` for tail
  wrappers, or tear down the frame (`pop`s + `leave`) immediately before `jmp`.
  Jumps to non-returning targets (`NORETURN` in `lint.py`, such as
  `eval_exception_unwind` or `fatal_error`) are not tail calls.

### Opcode Handlers

Opcode handlers use `DEF_FUNC_BARE` (ending with `DISPATCH`) or `DEF_FUNC name,
XX_FRAME` (ending with `leave` then `DISPATCH`). Remember that handlers are
entered via `jmp` from `eval_dispatch`, so `rsp` is **16-byte aligned on
entry** (opposite parity from `call`-entered functions):

- In a `DEF_FUNC_BARE` handler, calls require `(pushed_bytes) % 16 == 0`.
- In a `DEF_FUNC` handler (`push rbp` shifts `rsp` by 8), calls require
  `(FRAME + 8*pushes + extra) % 16 == 8`.

Skip trailing CACHE entries in the dispatch itself: `DISPATCH_SKIP n` /
`DISPATCH_S1_SKIP n` fetch the next instruction `2n` bytes past `rbx`, so no
separate `add rbx` is needed:

```nasm
    DISPATCH_SKIP 9
```

A separate `add rbx, 2n` belongs only where something between it and the
dispatch reads `[rbx - 2]` (a `*_LEAF` macro publishing `disp_ip`, or
`CHECK_EVAL_SIGNALS`).

## Section Separators and Docblocks

Heavy separator for every function, exactly 79 columns (`;; ` + 76 `=`):

```nasm
;; ============================================================================
;; function_name(rdi = what, rsi = what) -> rax = what
;; Fails: 0
;; Brief description.
;; ============================================================================
```

- Use `;;` for separator blocks and docblock text; use `;` for inline comments.
- Always include a `->` signature line documenting input registers, return
  register(s), and failure value.
- Include a `Fails:` line (`Fails: 0`, `Fails: 0?`, or `Fails: -1`) whenever a
  called function can set an exception and return an error sentinel (see
  [Error Handling](#error-handling)).
- Internal calling conventions (verified by `check_abi_contracts` in `lint.py`):
  - `;; ABI: leaf` — frameless (`DEF_FUNC_BARE`), zero callee-saved writes, no
    non-preserve `call` on the fast path (cold tail `jmp` to a slow helper is
    allowed). Optional `;; Clobbers: <regs>` pins the exact modified GPR set
    (no non-preserve tail `jmp` when `Clobbers:` is present).
  - `;; ABI: preserve` — preserves every GPR except those listed in
    `;; Clobbers:` (default `none`). Auto-discovered by `tests/align_probe.py`
    so macros may invoke it without 16-byte stack alignment padding.
- Ownership transfer (`*_steal*` helpers): consumed parameters follow
  **steal-on-success** semantics — ownership transfers to the container iff the
  callee returns success (`0`); on failure (`-1`), the caller retains ownership
  (matching opcode handler Rule A unwind balance). Duplicates or overwritten
  entries are released *after* `OBJ_UNLOCK`.

## Comments

- **Current state only.** Describe what the code does now and why its
  invariants hold. Do not write historical narratives ("used to...", "before
  this fix...", "was reverted...") — git history is the changelog.
- **Inline comments:** single semicolon, aligned near column 32. Comment the
  *why* and *what* (new register bindings, non-obvious branch conditions, phase
  transitions), not the instruction mnemonic.

```nasm
    mov rdi, [r12 + PyFrame.code]   ; rdi = code object
    lea rbx, [rdi + PyCodeObject.co_code]
    VPOP rax                        ; rax = return value
```

## Formatting

- **Lowercase** instructions, registers, and directives
- **4-space indentation** under labels (no tabs)
- Labels, `DEF_FUNC*`, and `END_FUNC` flush at column 0
- Operands separated by comma-space: `mov rax, rbx`
- Hex constants: `0x` prefix, lowercase digits (`0x8080`, `0xff`)
- One instruction per line; blank line between logical blocks and functions

## Named Frame-Layout Constants

Never use raw `[rbp - N]` or `[rbp + N]`. Define named `equ` constants with a
2-3 letter prefix directly above the function (between its docblock and
`DEF_FUNC`), or in a shared block at the top of the file:

```nasm
;; ============================================================================
;; op_store_attr - Store an attribute -> dispatches
;; ============================================================================
SA_OBJ    equ 8
SA_VAL    equ 16
SA_NAME   equ 24
SA_FRAME  equ 24            ; + 0 pushes = 24 (+ push rbp = 32, handler aligned)
DEF_FUNC op_store_attr, SA_FRAME
    mov [rbp - SA_OBJ], rdi
    mov rsi, [rbp - SA_NAME]
```

- Always give `XX_FRAME` a trailing comment showing the alignment arithmetic.
- Derive offsets that sit below embedded structs symbolically
  (`CS_UNIT equ 48 + CompUnit_size`) so growing a struct cannot overlap scalar
  slots.
- `rsp`-relative scratch (`[rsp + 8]`) is exempt from `check_frame_offsets`.

## Struct Field Access and Header Files

Always use named struct fields from `src/include/*.inc`; never hardcode byte
offsets.

```nasm
; Good:
mov rax, [rdi + PyObject.ob_type]
mov rcx, [rax + PyTypeObject.tp_call]

; Bad:
mov rax, [rdi + 16]
mov rcx, [rax + 72]
```

**4-byte (`resd 1`) fields must be read into 32-bit registers.** A 64-bit load
silently reads the adjacent field into the upper 32 bits:

```nasm
mov edx, [rsi + Token.len]      ; correct — zero-extends into rdx
mov rdx, [rsi + Token.len]      ; wrong — lint error
```

Declare every field at its real width (`resd 1` for 4-byte fields, `resq 1` for
8-byte fields). Never widen a 4-byte field to `resq` to bypass lint.

Header conventions (`src/include/*.inc`):

```nasm
; frobnicate.inc - Frobnicator layout

%ifndef FROBNICATE_INC
%define FROBNICATE_INC

struc PyFrobnicateObject
    .ob_ref_local:  resd 1  ; +0:  owner-local refcount
    .ob_ref_shared: resd 1  ; +4:  atomic shared refcount << 2 + flags
    .ob_tid:        resd 1  ; +8:  owner thread ID (0 = immortal)
    .ob_mutex:      resd 1  ; +12: per-object 32-bit futex
    .ob_type:       resq 1  ; +16: PyTypeObject*
    .payload:       resq 1  ; +24: frob payload
endstruc

%endif ; FROBNICATE_INC
```

- Include guard named for the filename in `UPPER_SNAKE`, echoed on `%endif`.
- Trailing byte-offset comment on each struct field.
- Use NASM's generated `<Struct>_size` as `tp_basicsize`; never hand-count.

## Addressing Globals and Per-Thread State (`gs`)

**Process-wide globals** must always be addressed rip-relatively (`[rel sym]`):

```nasm
lea rdi, [rel exc_TypeError_type]
cmp byte [rel rt_threaded], 0
```

**Per-thread interpreter state** (`src/include/threadstate.inc`) is addressed
through the `gs` segment base (`ThreadState`):

```nasm
mov rax, [gs:ThreadState.current_exception]
mov rcx, [gs:ThreadState.tb_seen + rdx*8]
TS_LEA rdi, ts_errbuf               ; linear address via ThreadState.ts_self
```

`lea` ignores segment overrides, so always use `TS_LEA reg, field` (or read
`[gs:ThreadState.ts_self]`) when taking the address of a `ThreadState` field.

## Stack Alignment

SysV x86-64 requires `rsp % 16 == 0` at every `call`:

- **Normal `DEF_FUNC` (`call`-entered):** `(FRAME + 8*pushes + extra_sub) % 16 == 0`.
- **Opcode handler (`jmp`-entered):**
  - `DEF_FUNC_BARE`: `(8*pushes + extra_sub) % 16 == 0` at every `call`.
  - `DEF_FUNC`: `(FRAME + 8*pushes + extra_sub) % 16 == 8` at every `call`.

Pad the frame size rather than adding dummy callee-saved pushes. If a prologue
carves stack space with `sub rsp` after the pushes and addresses it off `rbp`,
adjust matching `sub rsp`/`add rsp` pairs together rather than growing the
`DEF_FUNC` frame. Use `; lint: pushes=N` on a `DEF_FUNC` line only when entry
pushes occur on a path lint cannot statically trace.

## Register Safety

**Caller-saved registers (`rax`, `rcx`, `rdx`, `rsi`, `rdi`, `r8`-`r11`,
`xmm0`-`xmm15`)** are never live across any `call` or any refcount/value/lock
macro that may call out. Preserve values across calls via `[rbp - XX_FIELD]`
locals or balanced `push`/`pop` pairs (keeping `rsp` 16-byte aligned).

**Callee-saved registers (`rbx`, `r12`-`r15`):**

- Never write a callee-saved register without pushing it on entry.
- Every `ret` path (including error exits) must pop the exact mirror of entry
  pushes.
- In opcode handlers (`src/opcodes/*.asm`), `rbx`/`r12`/`r13`/`r15` hold VM
  state (`r15` = `ThreadState*`, enforced by `check_handler_vm_regs`) and must
  be preserved; `r14` is free callee-saved scratch for handlers. Use `*_VM`
  refcount/publish macros inside handlers and default `gs:` macros in regular
  SysV functions (including non-handler helpers inside `src/opcodes/*.asm`).
- In `src/compiler/*.asm`, `r14` and `r15` are ordinary callee-saved registers.

## Free-Threaded Runtime and Synchronization

apython runs free-threaded with no GIL (`sys._is_gil_enabled() == False`). All
synchronization primitives live in `src/include/sync.inc`, `src/sync.asm`,
and `src/runtime.asm`; `src/attach.asm` / `src/include/attach.inc` attach and
detach threads.

### Object Header and Biased Reference Counting (BRC)

Every heap object begins with the 24-byte `PyObject` header:

| Offset | Field | Width | Meaning |
|--------|-------|-------|---------|
| `+0` | `ob_ref_local` | `resd 1` | Owner-thread non-atomic refcount (`0xFFFFFFFF` = immortal) |
| `+4` | `ob_ref_shared` | `resd 1` | Atomic remote refcount `<< 2` + `REF_MERGED_BIT` (1) / `REF_QUEUED_BIT` (2) |
| `+8` | `ob_tid` | `resd 1` | Owner `ts_tid` (`0` = immortal, `0xFFFFFFFF` = merged) |
| `+12` | `ob_mutex` | `resd 1` | Direct 32-bit Linux futex lock |
| `+16` | `ob_type` | `resq 1` | `PyTypeObject*` |

- Initialize freshly allocated non-GC objects with `INIT_OBJ_RC reg` (or
  scratch-aware `INIT_OBJ_RC_S reg, scratch` on hot allocation paths to avoid
  `push`/`pop`; sets `ob_ref_local = 1`, `ob_ref_shared = 0`,
  `ob_tid = gs:ThreadState.ts_tid`, `ob_mutex = 0`). `gc_alloc` initializes the
  header automatically.
- Static immortal objects (types, singletons) start with:
  ```nasm
      dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
      dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
      dq type_type                ; ob_type
  ```

### Leaf Locks and Blocking Calls

| Macro | Purpose | Register effects |
|-------|---------|-----------------|
| `OBJ_LOCK reg` / `OBJ_UNLOCK reg` | `rt_threaded`-gated leaf lock on `[reg + PyObject.ob_mutex]` | Preserves all GPRs (clobbers flags) |
| `OBJ_LOCK2 r1, r2` / `OBJ_UNLOCK2 r1, r2` | Ordered two-object leaf lock (ascending address; safe when `r1 == r2`) | Preserves all GPRs |
| `RT_LOCK_GATED sym` / `RT_UNLOCK_GATED sym` | `rt_threaded`-gated global futex lock | Preserves all GPRs |
| `RT_LOCK sym` / `RT_UNLOCK sym` | Always-active global futex lock | Preserves all GPRs |
| `ALLOW_THREADS_BEGIN` / `ALLOW_THREADS_END` | Detach/reattach thread (`TS_STATE_DETACHED`) around blocking syscalls/C calls | `BEGIN` clobbers caller-saved; `END` preserves `rax`, `rdx` |
| `BLOCKING_CALL fn` | Call `fn` while detached from STW | Passes `rdi..r9`; returns `rax`, `rdx` |
| `CHECK_EVAL_SIGNALS` | Poll `eval_breaker` (`EB_STOP_WORLD`, `EB_SIGNAL`, `EB_BRC_MERGE`, `EB_GC_COLLECT`) | Preserves eval regs |

**Strict leaf-lock invariant:** Never hold `OBJ_LOCK` / `OBJ_LOCK2` /
`RT_LOCK*` across Python callbacks (`__eq__`, `__hash__`, `__repr__`, `__del__`,
weakref callbacks), blocking syscalls, or any `DECREF` that may drop to zero.
Snapshot data or take an owned reference under the lock, release the lock, then
invoke callbacks or `DECREF`.

**Detach invariant:** Between `ALLOW_THREADS_BEGIN` and `ALLOW_THREADS_END` (or
inside `BLOCKING_CALL`), never touch Python objects, allocate/free, modify
refcounts, or raise exceptions.

## Error Handling ("Errors Return" Protocol)

Only opcode handlers (`src/opcodes/*.asm` and `src/eval.asm`) may jump into the
unwinder (`RAISE`, `raise_exception`, `ERR_*_JUMP`, `jmp eval_exception_unwind`).
Every other function records an exception and returns an error sentinel so all
native frames unwind cleanly and release owned references. `check_raise_wall`
enforces this tree-wide.

### Docblock `Fails:` Contract and Caller Macros

| Docblock | Meaning | Caller checks with |
|----------|---------|-------------------|
| `;; Fails: 0` | `0` always means failure (exception pending) | `ERR_NULL .fail` |
| `;; Fails: 0?` | `0` with exception pending means failure; `0` alone is a valid miss/None/exhaustion | `ERR_PENDING .fail` (or `ERR_DICT_GET .fail` for `dict_get`) |
| `;; Fails: -1` | `-1` with exception pending means failure | `ERR_M1 .fail` (or `ERR_DICT_IDX .fail` for `dict_get_index`) |

`check_must_check` requires every `call` to a `Fails:` function to be followed
within 3 instructions by an `ERR_*` check, or annotated with `; err: <reason>`
explaining why the check is deferred or unnecessary.

### Error Macros (`src/include/macros.inc`)

| Macro | Scope | Behavior |
|-------|-------|----------|
| `SET_EXC exc_type, "msg"` | Anywhere (except compiler passes) | Records exception, sets `rax = 0`, returns normally |
| `FAIL exc_type, "msg", .fail` | Anywhere (except compiler passes) | `SET_EXC` then `jmp .fail` |
| `NO_KEYWORDS_RET "msg", .fail` | Builtins / `tp_new` | Rejects pending kwargs via `SET_EXC` + `jmp .fail` |
| `NO_KEYWORDS_TP_INIT_RET type, "msg", .fail` | `tp_init` | Rejects pending kwargs on exact base type |
| `ERR_NULL .fail` / `ERR_PENDING .fail` / `ERR_M1 .fail` | Anywhere | Branch to `.fail` on returned error |
| `ERR_DICT_GET .fail` / `ERR_DICT_IDX .fail` | Anywhere | Check `dict_get` / `dict_get_index` failure (`rdx == -2`) without reading `gs` on misses |
| `RAISE exc_type, "msg"` | Handlers only | Jump into `eval_exception_unwind` (never returns) |
| `ERR_NULL_JUMP` / `ERR_PENDING_JUMP` / `ERR_M1_JUMP` / `ERR_DICT_*_JUMP` | Handlers only | Jump directly into `eval_exception_unwind` when callee failed |
| `PUBLISH_FRAME [scratch]` | Handlers only | Publish `disp_ip = rbx - 2` and `disp_sp = r13` lazily before any `VPOP`, `call`, `RAISE`, or `*_VM` decref |
| `PUBLISH_SP_VM` | Handlers only | Sync `r13` into the running frame's `disp_sp` before a `RAISE`, when `r12` may not be that frame |
| `DUNDER_EXC_SAVE slot` / `DUNDER_RAISED slot, .lbl` | Anywhere | Snapshot `gs:ThreadState.current_exception` and branch if a call raised a new exception |

### Handler Unwind Balance (`check_unwind_balance`) & Lazy State Publication (`check_lazy_publish`)

`DISPATCH` does **not** store `PyFrame.disp_ip`/`disp_sp` on every bytecode.
Pure-leaf handlers and specialized fast paths skip both stores completely (using
`DECREF_V_LEAF` / `DECREF_OBJ_LEAF` so cold refcount-zero
deallocs still publish `disp_ip = rbx - 2`). `eval_hook_thunk`, `CHECK_EVAL_SIGNALS`,
and non-leaf handlers execute `PUBLISH_FRAME` before any `VPOP`, `call`, or `RAISE`.
Once published, `eval_exception_unwind` decrefs every slot up to `disp_sp`, so a
handler that `VPOP`s operands must follow one of two rules on any `RAISE` path:

- **Rule A:** Do not decref the popped operand and do not republish `r13` — the
  unwinder releases it.
- **Rule B:** Decref (or transfer) the popped operand and immediately store
  `r13` to `[r12 + PyFrame.disp_sp]` (or `PUBLISH_SP_VM`) before `RAISE`.

Never mix A and B (that double-decrefs the popped slot).

Place error labels at the bottom of each function, jumping forward to them from
the main path. Error returns must pop callee-saved registers in exact mirror
order.

### Exception Cleanliness

Ordinary code executes with `gs:ThreadState.current_exception == 0`. Anything
that runs Python while an exception is in flight (finalizers, weakref
callbacks, trace hooks, traceback printing) must save/restore it via
`exc_fetch` / `exc_restore` (`src/eval.asm`). Verify with `make EXC_STRICT=1`,
which traps (`ud2`) if any instruction finishes or C entry runs with a stale
pending exception.

## Stack Macros (`src/include/macros.inc`)

Never manipulate `r13` directly outside stack macros:

| Macro | Purpose |
|-------|---------|
| `VPUSH reg` | Push an already-encoded Value |
| `VPUSH_PTR reg` | Push a heap pointer (a pointer is its own Value) |
| `VPUSH_INT reg, scratch` | Push an int64, boxing on overflow outside `[-2^50, 2^50)` |
| `VPUSH_FLOAT reg, scratch` | Push raw float64 bits |
| `VPUSH_NONE` | Push `none_singleton` (immortal, no refcount write) |
| `VPUSH_BOOL reg` | Push `bool_true`/`bool_false` for `0`/`1`; clobbers `reg` |
| `VPUSH_NULL` | Push NULL Value (`0`) |
| `VPOP reg` | Pop one Value |
| `VPEEK reg` | Read TOS Value without popping |
| `VDROP n` / `VUNDROP n` | Drop or restore `n` stack slots without decref |
| `FRAME_PUSH_NONE frame, scratch` / `FRAME_PUSH_VALUE frame, val, scratch` | Push onto another frame's value stack |
| `SPUSH_PTR reg` | Build a 16-byte-aligned 1-arg array on the machine stack (`add rsp, 16` after call) |
| `SAVE_EVAL_REGS` / `RESTORE_EVAL_REGS` | Push/pop `rbx, r12-r15` (5 pushes — flips 16-byte parity) |

`VPUSH_INT` and `VPUSH_FLOAT` clobber both operands, and their scratch register
must not be `rax`. `VPUSH_INT` may call `val_from_i64_p` on overflow.

## Value Macros (`src/include/value.inc`)

See `valuebox.md` for the 64-bit NaN-boxed encoding.

### Classify (value and scratch must be distinct registers)

| Macro | Branch after |
|-------|-------------|
| `V_TEST_PTR v, scratch` | `jbe` = non-NULL pointer, `ja` = NULL or immediate |
| `V_IS_INT v, scratch` | `jae` = int immediate |
| `V_IS_FLOAT v, scratch` | `jb` = float immediate |
| `V_TEST_PTR_M m64, scratch` | Same as `V_TEST_PTR` on memory |
| `V_TEST_INT_M m64, scratch` | Same as `V_IS_INT` on memory |
| `V_TEST_F64_M m64, scratch` | Same as `V_IS_FLOAT` on memory |
| `VALUE_EQ_FAST elem, needle, scratch, eq_lbl, ne_lbl` | Fast identity/immediate equality check for containers |

### Convert

| Macro | Notes |
|-------|-------|
| `V_FROM_F64 bits, scratch` | In place; purifies tag-space NaNs to `V_CANON_NAN` |
| `V_TO_F64 v` | In place; caller must know `v` is a float |
| `V_FROM_I64 i, scratch, ovf_label` | Branches to `ovf_label` outside `[-2^50, 2^50)`; caller boxes |
| `V_TO_I64 v` | In place |
| `V_INT(n)` | Assemble-time Value constant for `n` in `[-2^50, 2^50)` (`mov rdx, V_INT(0)`) |
| `V_PACK_I64 i, scratch` | Boxes on overflow (contains a `call`; scratch != `rax`) |

## Refcounting Macros

| Form | Use when |
|------|----------|
| `call obj_decref` / `call obj_incref` | Pointer already in `rdi`; NULL-safe, BRC-aware, out of line (default) |
| `INCREF reg` | Known non-NULL heap pointer, inline BRC fast path (preserves all GPRs) |
| `INCREF_OBJ reg, scratch` / `INCREF_OBJ_VM reg, scratch` | Known non-NULL heap pointer, inline BRC fast path using explicit scratch (no `push`/`pop`) |
| `DECREF_REG reg` | Known non-NULL heap pointer, inline BRC fast path; clobbers `rdi` |
| `DECREF_OBJ reg, scratch` / `DECREF_OBJ_VM reg, scratch` | Known non-NULL heap pointer, inline BRC fast path using explicit scratch (no `push`/`pop`); clobbers `rdi` on slow path |
| `INCREF_V value, scratch` | Any Value; no-op unless non-NULL pointer |
| `DECREF_V value, scratch` | Any Value; NULL-safe, BRC-aware |
| `XDECREF_V value, scratch` | Alias of `DECREF_V` for readability at nullable sites |
| `DECREF_V_LEAF value, scratch` / `DECREF_OBJ_LEAF reg, scratch` | Pure-leaf opcode handlers (no prior `PUBLISH_FRAME`; `r12 == PyFrame*` and `rbx == ip + 2` intact): publishes `disp_ip` only on cold refcount-zero dealloc (`DECREF_OBJ_LEAF` avoids `push`/`pop`) |

- **`INCREF` does not check for NULL or immediates.** Use `INCREF_V` for
  arbitrary Values or `call obj_incref` for nullable pointers.
- **Every `DECREF` form may call `obj_dealloc` (or `rt_brc_decref_remote`)** on
  its slow path, clobbering all caller-saved registers.
- **Guard redundant `mov rdi, rdi` in macros** using `%ifnidni %1, rdi` when
  writing new macros that pass an operand in `rdi`.
- **One state machine.** Every form above is a wrapper over `_RC_INC` /
  `_RC_DEC` in `value.inc` (flags `RCF_VALUE`, `RCF_SAVED`, `RCF_KEEPRDI`,
  `RCF_LEAF`). Change refcounting there, never in a wrapper, and never
  open-code the owner/immortal/remote/sharded arms.
- **Cold arms are out of line.** The owner and immortal paths stay in the
  caller's code; the remote and sharded arms and both dealloc calls are laid
  down in `.text.unlikely` (`make NO_COLD_SPLIT=1` keeps them inline for A/B
  measurement).

## Hot and Cold Code

- `COLD_BEGIN` / `COLD_END` (`value.inc`) bracket rarely-run code: it goes to
  `.text.unlikely`, which `ASM_INIT` declares executable and `ld` gathers
  into one run ahead of `.text`. Enter it with a `jcc` from the hot path and
  leave it with an explicit `jmp` back; nothing may fall through either
  boundary.
- `src/eval.asm` and `src/opcodes/*.asm` write `section .text.hot` wherever
  another file would write `section .text`; `ASM_INIT` declares it
  executable. Other files stay in `.text`.
- Macros that switch sections internally (`CSTRING`, `COLD_*`) use the
  bracketed `[section ...]` primitive and return with `__?SECT?__`, so they
  work in any code section. Never hard-code `section .text` in a macro.
- A cold fragment belongs to no function symbol: GDB shows its `..@N.label`
  name, and `tests/align_probe.py` walks it as part of the function that
  jumped there.

## Other Common Macros

| Macro | Notes |
|-------|-------|
| `DISPATCH` / `DISPATCH_S1` | Decode and jump via `opcode_dispatch_table` (State 0) or `opcode_dispatch_table_s1` (State 1, TOS in `r14`; spills under `NO_STACK_CACHE=1`); clobbers `rax`, `rcx`, `rdx`; advances `rbx` by 2; never returns |
| `CSTRING reg, "text"` | Inline `.rodata` string; always returns to `.text` |
| `CSTRING_DUNDER reg, "name"` | Inline `.rodata` dunder string |
| `LOAD_CO_NAMES reg` | Load `gs:ThreadState.eval_co_names` |
| `TS_LEA reg, field` | Compute linear address of a `ThreadState` field via `ts_self` |
| `RET_NULL` | `xor eax, eax` (NULL Value in `rax`) |
| `RET_NONE` / `RET_TRUE` / `RET_FALSE` | Immortal singleton Value in `rax` |
| `RET_BOOL_RAX` | `0`/`1` in `rax` -> immortal bool Value in `rax` (clobbers `rdx`) |
| `LOAD_NONE dst` | `lea dst, [rel none_singleton]` (immortal; no refcount write needed) |
| `IS_NONE v, scratch` | Sets `ZF=1` if `v == none_singleton` (`v` may be memory) |
| `REQUIRE_SELF type[, args_reg]` / `REQUIRE_SELF_BARE` | Validate receiver type on unbound builtin method calls |
| `MODULE_ADD_FUNC dict, fn, "name"` | Register a builtin function in a module dict |
| `MRO_NEXT walker, origin` | Calls `type_mro_next` (clobbers caller-saved; `walker != rdi`, `origin != rsi`) |
| `REQUIRE_LIST_TYPE t, scratch, fail` | `t` is a `PyTypeObject*` (also `_TUPLE_`, `_DICT_`, `_STR_`, `_INT_`) |
| `LOAD_INST_DICT dst, inst, none_lbl` / `STORE_INST_DICT` | Instance dict access honoring `TP_DICT_AT_TAIL` |
| `CLEAR_ATTR_ERROR_PENDING` / `GETATTR_HOOK_SKIP` | Attribute lookup helper macros |
| `C_RECURSION_ENTER lbl` / `C_RECURSION_LEAVE` | Native recursion guard (clobbers `rax`) |
| `INT_OBJ_LIMBS dst, obj` / `INT_OBJ_I64 obj, scratch, wide_lbl` | A heap int's limb pointer / its value when it fits an int64 |
| `ENTRY_CLASSIFY entry, empty, tomb` | Classify `DictEntry` (falls through if occupied) |
| `VISIT_V v, scratch` / `VISIT_PTR p` | GC `tp_traverse` helpers (`call r14`; caller-saved clobbered) |

### Macro Hazards

- **`macros.inc` includes `value.inc` (which includes `threadstate.inc` and
  `sync.inc`), but NOT `object.inc`.** Any file using struct offsets
  (`INCREF`/`DECREF`, `REQUIRE_*`, `OBJ_LOCK`, `FRAME_PUSH_*`) must `%include
  "object.inc"`.
- **Macros declare their own externs.** `VPUSH_NONE`, `RET_NONE`, `LOAD_NONE`,
  `IS_NONE`, `RET_TRUE`/`FALSE`, `VPUSH_BOOL`, `SET_EXC` and the rest carry
  the `extern` for the symbol they name; the including file adds none.
- **Never hand-inline a macro's expansion.** `check_hand_inlined` enforces it
  for `LOAD_NONE`, `RET_NONE`/`TRUE`/`FALSE`, `RET_NULL` and `ERR_NULL`.

## Addressing Idioms

```nasm
mov rdi, [r12 + rcx*8 + PyFrame.localsplus] ; local's Value
lea rbx, [rbx + rcx*2]                      ; advance IP by arg words
mov rax, [r15 + ThreadState.eval_co_consts]
mov rax, [rax + rcx*8]                      ; co_consts[arg] (Value — classify before deref)
LOAD_CO_NAMES rsi
mov rsi, [rsi + rcx*8]                      ; co_names[arg]
```

## `src/compiler/` Differs

- **Never call `raise_exception`, `SET_EXC`, or `FAIL` from compiler passes.**
  Compiler passes execute before any Python frame exists. Record errors with
  `comp_error()` and return `0`; only `compile.asm` and `comperr.asm` may
  install pending exceptions (enforced by `check_raise_wall`).
- **The first error wins.** After `comp_error()`, the parser continues in panic
  mode (returning `ENDMARKER`) so loops terminate cleanly without overwriting
  the first diagnostic.
- **`CompUnit.names` and `.consts` hold borrowed references** owned by the
  object arena; intern through `comp_intern_cstr` / `comp_intern_keep`.
- **`r14` and `r15` are callee-saved** here (not VM scratch / `ThreadState*`).
- All scoped checks (`check_tailjumps`, `check_callee_saved`,
  `check_saved_writes`) apply strictly.

## Data Sections

```nasm
section .rodata
my_name_str: db "mytype", 0

section .data
align 8
global my_type
my_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq my_name_str              ; tp_name
    ; ... remaining PyTypeObject slots (33 qwords total) ...
```

- Static type objects are flat runs of `dq` in `PyTypeObject` order with
  trailing `; tp_field` comments (no `istruc`/`at`/`iend`), 8-byte aligned,
  verified to exact `PyTypeObject` width by `check_type_tables`.
- Null-terminate all C strings; use `CSTRING` for inline `.rodata` strings.
- `global` is used for data symbols; functions get `global` from `DEF_FUNC*`.
- Always write an explicit `section .text` before any function following data.

## Encoding Micro-Optimizations

Prefer shorter encodings when semantically equivalent:

| Prefer | Over | Why |
|--------|------|-----|
| `xor eax, eax` | `mov rax, 0` | 2 bytes vs 7, breaks dependency chains |
| `test eax, eax` | `test rax, rax` | 2 bytes vs 3 when 32-bit safe |
| `test reg, reg` | `cmp reg, 0` | Shorter, identical flags, macro-fuses |
| `mov eax, 5` | `mov rax, 5` | 5 bytes vs 7; 32-bit write zero-extends |
| `mov edi, edi` | `and rdi, 0xffffffff` | 2 bytes vs 7, same zero-extend |
| `movzx eax, byte [m]` | `movzx rax, byte [m]` | Shorter, identical result |
| `lea` | `shl` + `add` | Preserves flags, often fewer instructions |
| `inc` / `dec` | `add 1` / `sub 1` | 1 byte shorter |
| `mov rdx, V_INT(0)` | `mov rdx, 0` + `V_PACK_I64` | Single assemble-time folded constant |

`check_encoding` and `check_const_value` enforce the first four and `V_INT`
tree-wide. When live CPU flags require the longer `mov`/`cmp` form, annotate
the line with `; lint: flags` stating which flag is live.

## SIMD

The floor is **x86-64-v2**, with no runtime `cpuid` dispatch. Vector code is
SSE2. Past SSE2 the tree uses exactly three instructions: `roundsd` (SSE4.1)
for floor/ceil/trunc, `popcnt`, and `tzcnt` on a value already known nonzero,
which a pre-BMI1 CPU decodes as `rep bsf` with the same result. No AVX.
`tests/binary_probe.py` reads every instruction in the binary and fails on
anything else past SSE2; adding one raises the floor, so it is a decision,
made in `ISA_ALLOWED` there.

- **Always `movdqu`, never `movdqa`.** Heap buffers and `PyStrObject.data` are
  not guaranteed 16-byte aligned.
- **Vector loop only while `len >= 16`.** Finish with a scalar tail; never read
  past buffer bounds.
- **Keep a scalar fast path for short inputs** and benchmark before changing
  prologues (XMM setup can regress short-input workloads).
- **Use `pmovmskb`** for ASCII high-bit checks and `pcmpeqb` + `pmovmskb` +
  `bsf` for byte scans.

## Debugging and Validation Tools

- **Static lint:** `python3 src/compiler/lint.py` (runs in `make check`).
- **Selftests:** `./apython --selftest-value`, `--selftest-compile`,
  `--selftest-alloc`, `--selftest-sync`.
- **GDB:** Built with `-g -F dwarf` and frame pointers (`bt`, `disassemble`,
  `info registers`).
- **Valgrind:** `make NO_INT_FREELIST=1` + `APYTHON_MALLOC=libc valgrind ...`
  so freed blocks return immediately to libc for use-after-free detection.
- **Diagnostic flags:** `EXC_STRICT=1` (trap stale pending exceptions),
  `INT_STRESS=1` (box `|n| >= 8`), `POOL_TINY=1` (1 MiB pool crossover),
  `NO_POOL=1` (disable pool allocator).

## What to Avoid

- Raw `[rbp +- N]` offsets or hardcoded struct byte offsets
- 64-bit loads of `resd 1` fields
- Bare `[symbol]` global references (always `[rel symbol]`)
- Live values in caller-saved registers across `call` or `DECREF*`
- Unpushed writes or unbalanced pops of callee-saved registers (`rbx`, `r12`-`r15`)
- Tail `jmp` from a `DEF_FUNC` without `leave` (prefer `DEF_FUNC_BARE`)
- Functions emitted while a data section is current
- Holding `OBJ_LOCK` across Python callbacks, blocking syscalls, or `DECREF`
- Calling `RAISE` / `raise_exception` outside `src/opcodes/` and `src/eval.asm`
- Ignoring a `Fails:` callee's error return
- Fall-through between functions, magic numbers, raw `global` + label, or missing `END_FUNC`
- Stale or historical comments ("used to...", "before this...")
