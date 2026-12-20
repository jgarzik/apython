# Assembly style guide

How to write x86-64 NASM in this codebase: the shape of a function, the macro
API, and the rules `src/compiler/lint.py` enforces. Read
[DESIGN.md](../DESIGN.md) first for the register convention, the free-threaded
runtime, and the runtime contracts this guide assumes.

The guide covers all of `src/`. Differences in `src/compiler/` are listed
under [Compiler code](#compiler-code).

NASM has no type system or ABI model. It cannot catch a 4-byte field read as
8 bytes, a misaligned frame, a clobbered callee-saved register, or an
unchecked error return. `lint.py` checks these statically and
`tests/align_probe.py` and `tests/binary_probe.py` check the linked binary;
all three run in `make check`. NASM itself runs with every warning enabled and
fatal.

## A function, end to end

```nasm
;; ============================================================================
;; thing_lookup(rdi = table, rsi = key Value) -> rax = owned Value, or 0
;; Fails: 0?
;; Returns the entry for key. 0 with no exception pending means absent.
;; ============================================================================
TL_TABLE  equ 8
TL_KEY    equ 16
TL_FRAME  equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC thing_lookup, TL_FRAME
    push rbx
    mov [rbp - TL_TABLE], rdi
    mov [rbp - TL_KEY], rsi

    call thing_hash                 ; Fails: -1
    ERR_M1 .fail
    mov rbx, rax                    ; rbx = hash, live across the next call

    mov rdi, [rbp - TL_TABLE]
    OBJ_LOCK rdi
    ; ... probe; take an owned reference to the hit in rax ...
    mov rdi, [rbp - TL_TABLE]
    OBJ_UNLOCK rdi
.done:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .done
END_FUNC thing_lookup
```

What the example shows, and what the rest of this guide details:

- A `;;` docblock with a `->` signature line and a `Fails:` line.
- Named frame slots with the alignment arithmetic in a comment.
- `DEF_FUNC` and `END_FUNC`, flush at column 0.
- No value kept in a caller-saved register across a `call`.
- Every `Fails:` callee checked immediately with an `ERR_*` macro.
- A leaf lock released before returning, never held across a callback.
- An error exit that returns the sentinel through the normal epilogue.

## File structure

Order within every `.asm` file:

1. Header comment: what the file owns and the invariants it maintains.
2. `%include` directives, `macros.inc` first. In `src/compiler/`,
   `compiler.inc` is last.
3. `extern` declarations, grouped by category.
4. `section .text`.
5. Functions, each preceded by its docblock and frame-layout `equ` block.
6. `section .data`, `.rodata`, `.bss`.

```nasm
; frobnicate.asm - Frobnication subsystem for apython
;
; Every frobnicator leaves exactly one Value on the stack.

%include "macros.inc"
%include "object.inc"

extern ap_malloc
extern str_from_cstr

section .text
```

- `macros.inc` includes `value.inc`, `threadstate.inc`, and `sync.inc`, but
  not `object.inc`. Include `object.inc` in any file that uses struct
  offsets, refcount macros, locks, or `REQUIRE_*`.
- `macros.inc` runs `ASM_INIT`; no file invokes it.
- An `extern` may sit directly above the one function that needs it.
- A function may be followed by its own data, provided an explicit
  `section .text` precedes the next function.
- `src/eval.asm` and `src/opcodes/*.asm` write `section .text.hot` wherever
  another file writes `section .text`.
- Each `src/opcodes/*.asm` file opens with the register-convention comment
  block; copy it from an existing handler file.

## Naming and formatting

| Kind | Convention | Examples |
|------|-----------|----------|
| Global functions | `snake_case` | `type_call`, `str_from_cstr` |
| Type methods (regular and dunder) | `<type>_method_<name>` | `list_method_append`, `dict_method_len` |
| Local labels | `.dot_prefixed` | `.fail`, `.done`, `.not_found` |
| Constants and `equ` | `UPPER_SNAKE` | `V_INT_LO`, `OBJ_HEADER_SIZE` |
| Frame-layout `equ` | 2-3 letter prefix + field | `CL_NARGS`, `LA_OBJ` |
| Macros | `UPPER_SNAKE` | `VPUSH`, `DECREF_REG`, `DEF_FUNC` |
| Struct fields | `.dot_prefixed` | `.ob_type`, `.tp_call` |

- Lowercase instructions, registers, and directives. Hex is `0x` with
  lowercase digits.
- Four-space indentation, no tabs. Labels, `DEF_FUNC*`, and `END_FUNC` sit at
  column 0.
- One instruction per line, operands separated by comma-space.
- Use descriptive local labels (`.check_overflow`, not `.L1`). Standard exits
  are `.fail`, `.done`, and `.ret`.

### Comments

- `;;` for docblocks and separators, `;` for inline comments aligned near
  column 32.
- Comment the why: new register bindings, non-obvious branch conditions,
  phase transitions. Do not restate the mnemonic.
- Describe current state only. No history ("used to", "before this fix");
  git history is the changelog.

```nasm
    mov rdi, [r12 + PyFrame.code]   ; rdi = code object
    VPOP rax                        ; rax = return value
```

## Defining functions

Always use `DEF_FUNC*` and `END_FUNC`. They emit the sized ELF `FUNC` symbol
that GDB, perf, the probes, and lint depend on.

| Macro | Emits | Use for |
|-------|-------|---------|
| `DEF_FUNC name` | `global` + `push rbp` / `mov rbp, rsp` | A function another file calls |
| `DEF_FUNC name, N` | The same + `sub rsp, N` | The same, with `N` bytes of locals |
| `DEF_FUNC_BARE name` | `global` + label, no prologue | Opcode handler, measured hot leaf, or tail-jumping wrapper |
| `DEF_FUNC_LOCAL name[, N]` | `static` + prologue | File-local helper |
| `DEF_FUNC_BARE_LOCAL name` | `static` + label, no prologue | File-local bare helper |

A function no other file names is `_LOCAL`. One that a header macro declares
`extern` on the file's behalf stays global with `; lint: exported` on its
`DEF_FUNC` line.

### Docblocks

Every function has a docblock between heavy separators of exactly 79 columns
(`;; ` plus 76 `=`):

- A `->` signature line naming input registers, return registers, and the
  failure value.
- A `Fails:` line when the function can record an exception (see
  [Error handling](#error-handling)).
- `;; ABI: leaf` for a frameless function that writes no callee-saved
  register and makes no call on its fast path. An optional `;; Clobbers:`
  line pins the exact set of modified registers.
- `;; ABI: preserve` for a helper that preserves every register except those
  on its `;; Clobbers:` line. Macros may call such a helper without aligning
  the stack.
- `*_steal*` helpers take ownership of their argument only on success; on
  failure the caller still owns it.

### Named frame and argument slots

Never write a raw `[rbp - N]` or index a `Value[]` argument vector as raw
`[reg + 8]`. Define frame-slot `equ` constants with a 2-3 letter prefix
between the docblock and `DEF_FUNC`, and give the frame size a comment with
the alignment arithmetic. Index `args` with `ARG0`..`ARG15` from `macros.inc`
(or per-function semantic `equ`s); lint enforces both.

```nasm
SA_OBJ    equ 8
SA_VAL    equ 16
SA_NAME   equ 24
SA_FRAME  equ 24            ; + 0 pushes = 24 (+ push rbp = 32, handler aligned)
DEF_FUNC op_store_attr, SA_FRAME
```

Derive an offset below an embedded struct symbolically (`CS_UNIT equ 48 +
CompUnit_size`) so a growing struct cannot overlap scalar slots. Functions
that share one frame layout may define it once at the top of the file.
`rsp`-relative scratch is exempt.

### Stack alignment

SysV requires `rsp % 16 == 0` at every `call`.

| Function kind | Entered by | Required at each `call` |
|---------------|------------|-------------------------|
| `DEF_FUNC` | `call` | `(FRAME + 8*pushes + extra_sub) % 16 == 0` |
| `DEF_FUNC_BARE` | `call` | An odd number of pushes, or `sub rsp, 8` |
| `DEF_FUNC` opcode handler | `jmp` | `(FRAME + 8*pushes + extra_sub) % 16 == 8` |
| `DEF_FUNC_BARE` opcode handler | `jmp` | `(8*pushes + extra_sub) % 16 == 0` |

- Pad the frame size instead of adding a dummy push.
- Many macros contain a `call`: every `DECREF*`, `VISIT_V`, `VISIT_PTR`,
  `MRO_NEXT`, `V_PACK_I64`, `OBJ_LOCK`, `OBJ_UNLOCK`, `SET_EXC`. A bare leaf
  that uses one must align first.
- `SAVE_EVAL_REGS` pushes five registers and flips the parity.
- A helper reached by both `call` and a handler's tail `jmp` cannot suit both
  parities; it starts with `NORETURN_ALIGN` if it never returns, or aligns
  `rsp` itself.
- Use `; lint: pushes=N` on a `DEF_FUNC` line only when entry pushes happen
  on a path lint cannot trace, and `; lint: aligned-entry` on a
  `DEF_FUNC_BARE` shared exit reached only by `jmp` from a framed function.

A misaligned call often surfaces far from its cause, for example as a fault
inside a C library or a spurious out-of-memory error.

### Bare functions and tail calls

- A tail `jmp` to another global function comes from a `DEF_FUNC_BARE`
  wrapper, or directly after the `pop`s and `leave` that tear down the frame.
- Jumps to non-returning targets (`NORETURN` in `lint.py`, such as
  `eval_exception_unwind`) are not tail calls.
- Unwinding is frame-pointer based, so a bare leaf hides its caller in `bt`.
  Use `DEF_FUNC_BARE` only for handlers, tail wrappers, and measured hot
  leaves.

### Opcode handlers

A handler is a `DEF_FUNC_BARE` that ends with `DISPATCH`, or a `DEF_FUNC` that
ends with `leave` then `DISPATCH`.

- `rbx`, `r12`, `r13`, and `r15` hold VM state and must be preserved; `r14`
  is scratch in State 0 handlers and the cached top of stack in State 1.
- Use the `*_VM` and `*_LEAF` macro forms. Helpers that are not handlers use
  the plain forms, even inside `src/opcodes/`.
- Run `PUBLISH_FRAME` before any `VPOP`, `call`, `RAISE`, or `*_VM` decref.
  A pure-leaf handler skips it and uses the `*_LEAF` decrefs.
- Skip trailing `CACHE` words in the dispatch itself with `DISPATCH_SKIP n`.
  Write a separate `add rbx, 2n` only where something between it and the
  dispatch reads `[rbx - 2]`.

## Register safety

**Caller-saved registers** (`rax`, `rcx`, `rdx`, `rsi`, `rdi`, `r8`-`r11`,
all `xmm`) are dead after any `call` and after any macro that may call:
every decref, lock, `V_PACK_I64`, `VPUSH_INT`. Keep a value across one in a
frame slot or a pushed callee-saved register.

**Callee-saved registers** (`rbx`, `r12`-`r15`):

- Push before the first write.
- Pop the exact mirror on every `ret` path, including error exits.
- Do not test a result register after the `pop` that restores it.
- When a function gains an output register, set it on every exit.

## Data access

### Struct fields

Use named fields from `src/include/*.inc`; never a hardcoded offset.

```nasm
mov rax, [rdi + PyObject.ob_type]       ; good
mov rax, [rdi + 16]                     ; bad
```

Access a 4-byte (`resd 1`) field with a 32-bit operand. A 64-bit load silently
reads the neighboring field into the upper half, and a 64-bit store overwrites
the neighboring field:

```nasm
mov edx, [rsi + Token.len]      ; correct, zero-extends into rdx
mov [rsi + Token.len], edx      ; correct, writes 4 bytes
mov rdx, [rsi + Token.len]      ; wrong, lint error
mov [rsi + Token.len], rdx      ; wrong, lint error
mov qword [rsi + Token.len], 0  ; wrong, lint error
```

Declare every field at its real width. Never widen a field to `resq` to quiet
lint.

A `str` may hold a NUL, so compare its data with a C string through
`str_data_cmp` (the `str`'s data in `rdi`) or `cstr_data_cmp` (in `rsi`).
`ap_strcmp` takes `"name\0x"` for `"name"`; it is for two C strings.

### Headers

```nasm
; frobnicate.inc - Frobnicator layout

%ifndef FROBNICATE_INC
%define FROBNICATE_INC

struc PyFrobnicateObject
    OB_HEAD                 ; +0:  the 24-byte object header
    .payload:       resq 1  ; +24: frob payload
endstruc

%endif ; FROBNICATE_INC
```

- The include guard is the filename in `UPPER_SNAKE`, echoed on `%endif`.
- Object structs open with `OB_HEAD`.
- Use NASM's generated `<Struct>_size`; never hand-count.
- Every macro and `%define` in a header needs a user somewhere in `src/`.

### Globals and thread state

Address every process-wide symbol rip-relatively:

```nasm
lea rdi, [rel exc_TypeError_type]
cmp byte [rel rt_threaded], 0
```

The one exception is the dispatch jump inside `DISPATCH`, which indexes
`opcode_table` by absolute address. Lint rejects an absolute reference in any
`.asm` file.

Address per-thread state through `gs`, or through `r15` in a handler:

```nasm
mov rax, [gs:ThreadState.current_exception]
mov rax, [r15 + ThreadState.eval_co_consts]     ; handlers only
TS_LEA rdi, ts_errbuf                           ; address of a field
```

`lea` ignores segment overrides, so `TS_LEA reg, field` is the only way to
take a `ThreadState` field's address. A `gs:` access is slower than a plain
one; on a hot path load `ThreadState.ts_self` once.

### Data sections

```nasm
section .rodata
my_name_str: db "mytype", 0

section .data
align 8
global my_type
my_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local = immortal, ob_ref_shared = 0
    dq 0                        ; ob_tid = 0 (immortal), ob_mutex = 0
    dq type_type                ; ob_type
    dq my_name_str              ; tp_name
    ; ... remaining PyTypeObject fields, one dq each ...
```

- A static type object is a flat run of `dq` in `PyTypeObject` order with a
  trailing `; tp_field` comment on each line. Lint checks the count.
- Use `alignb`, not `align`, inside `section .bss`.
- NUL-terminate C strings. Put constant strings in `.rodata` (enforced by
  lint; waive genuinely writable inline payloads with `; lint: mutable`).
- Write an explicit `section .text` before any function that follows data.

## Macro API

The macros are the project's internal API. Use them instead of their
expansions; lint rejects hand-inlined forms of the common ones. Definitions
and full comments are in `src/include/macros.inc`, `value.inc`, `sync.inc`,
`attach.inc`, `object.inc`, and `methodinit.inc`. Macros declare their own
`extern`s.

### Value stack

Never manipulate `r13` except through these.

| Macro | Purpose |
|-------|---------|
| `VPUSH reg` | Push an encoded `Value` |
| `VPUSH_PTR reg` | Push a heap pointer (a pointer is its own `Value`) |
| `VPUSH_INT reg, scratch` | Push an int64, boxing outside the immediate range. May call; clobbers both operands; scratch is not `rax` |
| `VPUSH_FLOAT reg, scratch` | Push raw float64 bits. Clobbers both operands; scratch is not `rax` |
| `VPUSH_NONE`, `VPUSH_NULL` | Push `None` or the NULL `Value` |
| `VPUSH_BOOL reg` | Push `True`/`False` for `1`/`0`; clobbers `reg` |
| `VPOP reg`, `VPEEK reg` | Pop, or read the top without popping |
| `VDROP n`, `VUNDROP n` | Drop `n` slots without decref, or restore them on a deopt path |
| `VREPLACE2 value`, `VREPLACE2_BOOL reg, scratch` | Replace the top two slots with one result |
| `FRAME_PUSH_NONE frame, scratch`, `FRAME_PUSH_VALUE frame, val, scratch` | Push onto another frame's stack |
| `SPUSH_PTR reg` | Build a one-argument array on the machine stack; `add rsp, 16` after the call |
| `SAVE_EVAL_REGS`, `RESTORE_EVAL_REGS` | Push or pop `rbx`, `r12`-`r15` |

### Values

See [valuebox.md](valuebox.md) for the encoding. The value and scratch
operands must be distinct registers.

| Macro | Result |
|-------|--------|
| `V_TEST_PTR v, scratch` | `jbe` = non-NULL pointer, `ja` = NULL or immediate |
| `V_IS_INT v, scratch` | `jae` = int immediate |
| `V_IS_FLOAT v, scratch` | `jb` = float immediate |
| `V_TEST_PTR_M`, `V_TEST_INT_M`, `V_TEST_F64_M` `m64, scratch` | The same tests on a `Value` in memory |
| `V_EXACT_INT_OR v, scratch, label` | Branch unless `v` is an exact `int` (immediate or heap, not `bool` or a subclass) |
| `V_FROM_F64 bits, scratch` | Float bits to an **owned** `Value`, in place; a NaN becomes a heap object |
| `V_FROM_F64_TMP bits, scratch` | The same for a borrowed argument that never reaches Python; owns nothing |
| `V_FLOAT_BITS_OR v, scratch, label` | Any float, immediate, heap, or subclass, to raw bits; branches otherwise |
| `V_EXACT_FLOAT_BITS_OR v, scratch, label` | The same, refusing a subclass |
| `V_TO_F64 v`, `V_TO_I64 v` | `Value` to raw bits or int64, in place; the caller knows the kind |
| `V_FROM_I64 i, scratch, ovf_label` | int64 to `Value`; branches out of range, and the caller boxes |
| `V_PACK_I64 i, scratch` | int64 to `Value`, boxing out of range. Contains a `call`; scratch is not `rax` |
| `V_INT(n)` | Assemble-time `Value` constant: `mov rdx, V_INT(0)` |
| `VALUE_EQ_FAST elem, needle, scratch, eq_lbl, ne_lbl` | Identity and immediate equality fast path for containers |
| `IS_NONE v` | `ZF = 1` if register `v` is `None` (immediate compare, no scratch clobbered) |
| `IS_TYPE reg, type_sym` | Compare a type-pointer register against a `PyTypeObject` symbol address |
| `IS_OBJ_TYPE obj, type_sym` | Compare `[obj + PyObject.ob_type]` directly against a `PyTypeObject` symbol |
| `CMP_SYM lhs, sym` | Compare a 64-bit register or `qword [mem]` against a link-time symbol address |
| `LOAD_NONE dst` | Load `None`; immortal, so no refcount write |
| `INT_OBJ_LIMBS dst, obj`, `INT_OBJ_I64 obj, scratch, wide_lbl` | A heap int's limb pointer, or its value when it fits an int64 |

Every int64 that becomes a `Value` goes through `V_PACK_I64`, `VPUSH_INT`, or
`val_from_i64`. Use `V_INT(n)` for a compile-time constant.

`V_TEST_PTR` takes NULL to its `ja` label along with every immediate, so a
`test v, v` / `jz` after it never branches; lint rejects one. When NULL
belongs at a different label, or is the common answer, test for it before
`V_TEST_PTR`.

### Reference counting

| Macro | Use when |
|-------|----------|
| `call obj_incref`, `call obj_decref` | Pointer in `rdi`; NULL-safe, out of line. The default |
| `INCREF reg` | Known non-NULL heap pointer; preserves all registers |
| `INCREF_OBJ reg, scratch` | The same with an explicit scratch, avoiding a push/pop |
| `DECREF_REG reg` | Known non-NULL heap pointer; clobbers `rdi` |
| `DECREF_OBJ reg, scratch` | The same with an explicit scratch |
| `INCREF_V value, scratch` | Any `Value`; no-op unless a non-NULL pointer |
| `DECREF_V value, scratch` | Any `Value`; NULL-safe |
| `XDECREF_V value, scratch` | Alias of `DECREF_V`, marking a nullable site |
| `INCREF_VM`, `INCREF_OBJ_VM`, `INCREF_V_VM`, `DECREF_VM`, `DECREF_REG_VM`, `DECREF_OBJ_VM`, `DECREF_V_VM`, `XDECREF_V_VM` | Handler forms of the above, addressing thread state through `r15` |
| `DECREF_V_LEAF value, scratch`, `DECREF_OBJ_LEAF reg, scratch` | Pure-leaf handlers that have not run `PUBLISH_FRAME`; publishes `disp_ip` only on the cold dealloc path |
| `INIT_OBJ_RC reg`, `INIT_OBJ_RC_S reg, scratch` | Initialize the header of a freshly allocated non-GC object. `gc_alloc` does this itself |

- `INCREF` does not check for NULL or immediates.
- Every decref may call `obj_dealloc`, which clobbers all caller-saved
  registers and can run arbitrary Python (`__del__`, weakref callbacks).
- All forms wrap `_RC_INC` and `_RC_DEC` in `value.inc`. Change refcounting
  there, and never open-code the owner, immortal, remote, or sharded arms.

### Errors

| Macro | Scope | Behavior |
|-------|-------|----------|
| `SET_EXC exc_type, "msg"` | Anywhere but compiler passes | Record an exception, set `rax = 0`, continue |
| `FAIL exc_type, "msg", .fail` | Anywhere but compiler passes | `SET_EXC`, then `jmp .fail` |
| `ERR_NULL .fail` | Anywhere | Branch if a `Fails: 0` callee failed |
| `ERR_PENDING .fail` | Anywhere | Branch if a `Fails: 0?` callee failed |
| `ERR_M1 .fail` | Anywhere | Branch if a `Fails: -1` callee failed |
| `ERR_DICT_GET .fail`, `ERR_DICT_IDX .fail` | Anywhere | Check `dict_get` or `dict_get_index` without a `gs:` load on a miss |
| `NO_KEYWORDS_RET "msg", .fail` | Built-ins, `tp_new` | Reject keyword arguments |
| `NO_KEYWORDS_TP_INIT_RET type, "msg", .fail` | `tp_init` | Reject keyword arguments on the exact base type |
| `DUNDER_EXC_SAVE slot`, `DUNDER_RAISED slot, .lbl` | Anywhere | Tell "dunder absent" from "dunder raised" around a call |
| `EXC_RAISED_SINCE slot, scratch, .lbl` | Anywhere | The same, for a call that may legitimately clear the pending exception |
| `GETATTR_HOOK_SKIP .have` | After a `tp_getattr` call | Skip the miss path when the attribute was found |
| `C_RECURSION_ENTER lbl`, `C_RECURSION_LEAVE` | Anywhere | Bound native recursion; clobbers `rax` |
| `RAISE exc_type, "msg"` | Handlers only | Jump into the unwinder; never returns |
| `ERR_NULL_JUMP`, `ERR_PENDING_JUMP`, `ERR_M1_JUMP`, `ERR_DICT_GET_JUMP`, `ERR_DICT_IDX_JUMP` | Handlers only | Jump into the unwinder if the callee failed |
| `PUBLISH_FRAME [scratch]` | Handlers only | Publish `disp_ip` and `disp_sp` |
| `PUBLISH_SP_VM` | Handlers only | Re-publish `r13` before a `RAISE` |
| `NORETURN_ALIGN` | Non-returning helpers | Align `rsp` in a helper reached at either parity |

### Returning

| Macro | Result in `rax` |
|-------|-----------------|
| `RET_NULL` | The NULL `Value` (`xor eax, eax`) |
| `RET_NONE`, `RET_TRUE`, `RET_FALSE` | The immortal singleton |
| `RET_BOOL_RAX` | `0`/`1` in `rax` to the matching bool; clobbers `rdx` |

These load `rax` only; write the epilogue and `ret` yourself.

### Locks and blocking calls

| Macro | Purpose | Registers |
|-------|---------|-----------|
| `OBJ_LOCK reg`, `OBJ_UNLOCK reg` | Leaf lock on an object's `ob_mutex`; a no-op while single-threaded | Preserves all; clobbers flags |
| `OBJ_LOCK2 r1, r2`, `OBJ_UNLOCK2 r1, r2` | Two objects in address order; safe when `r1 == r2` | Preserves all |
| `RT_LOCK_GATED sym`, `RT_UNLOCK_GATED sym` | Global futex lock, a no-op while single-threaded | Preserves all |
| `RT_LOCK sym`, `RT_UNLOCK sym` | Global futex lock, always taken | Preserves all |
| `IC_READ_LOCK_VM`, `IC_READ_UNLOCK_VM` | Bracket a lock-free inline-cache read in a handler | Preserves all |
| `ALLOW_THREADS_BEGIN`, `ALLOW_THREADS_END` | Detach the thread around a blocking syscall or C call | `BEGIN` clobbers caller-saved; `END` preserves `rax`, `rdx` |
| `BLOCKING_CALL fn` | Call `fn` detached | Passes `rdi`..`r9`; returns `rax`, `rdx` |
| `CHECK_EVAL_SIGNALS` | Poll the eval breaker in a handler | Preserves eval registers |

- **Leaf-lock rule.** Never hold a lock across a Python callback (`__eq__`,
  `__hash__`, `__repr__`, `__del__`, weakref callbacks), a blocking syscall,
  or a decref that may reach zero. Snapshot or take an owned reference under
  the lock, unlock, then call out. Release replaced entries after unlocking.
- **Detach rule.** While detached, never touch a Python object, allocate,
  change a refcount, or raise.
- **Lock order.** Instance before its dict. Never take `OBJ_LOCK` or
  `ic_spec_lock` inside an inline-cache read bracket.

### Dispatch and handler state

| Macro | Purpose |
|-------|---------|
| `DISPATCH`, `DISPATCH_S1` | Decode and jump to the next handler in State 0, or State 1 with the top of stack in `r14`. Clobbers `rax`, `rcx` |
| `DISPATCH_SKIP n`, `DISPATCH_S1_SKIP n` | The same, skipping `n` inline `CACHE` words |
| `LOAD_CO_NAMES reg` | Load the running code object's `co_names` |
| `FLOAT_PAIR_OR_DEOPT lbl`, `INT_PAIR_OR_DEOPT lbl`, `STR_PAIR_OR_DEOPT l, r, lbl` | Guard both operands of a specialized binary handler; branch to deopt otherwise |
| `IC_GUARD_*`, `IC_PROBE_NO_SHADOW` (`ic_guards.inc`) | Shared guards for global, instance-dict, and property caches |

### Objects, types, and registration

| Macro | Purpose |
|-------|---------|
| `REQUIRE_SELF type[, name]`, `REQUIRE_SELF_BARE` | Validate the receiver of an unbound built-in method call. The `_BARE` form is for `DEF_FUNC_BARE` |
| `REQUIRE_LIST_TYPE t, scratch, fail` (also `_TUPLE_`, `_DICT_`, `_SET_`, `_STR_`, `_INT_`) | Branch unless type `t` is the built-in or a subclass |
| `BINOP_REQUIRE_LEFT` | First instruction of a binary slot that must validate its left operand |
| `MRO_NEXT walker, origin` | Step an MRO walk. Calls; `walker` is not `rdi`, `origin` is not `rsi` |
| `LOAD_INST_DICT dst, inst, none_lbl`, `STORE_INST_DICT inst, val, scratch, none_lbl` | Instance `__dict__` access for any layout |
| `LOAD_INST_WORD dst, inst, none_lbl` | The same word without making a dict of an `InstValues` block |
| `SLOT_ADDR dst, inst, off` | Address of a `__slots__` word, including tail slots |
| `ENTRY_CLASSIFY entry, empty, tomb` | Classify a `DictEntry`; falls through if occupied |
| `VISIT_V v, scratch`, `VISIT_PTR p` | `tp_traverse` helpers. They `call r14`, the collector's visit callback, so a traverse must not use `r14` |
| `GC_SKIP_STATIC_TYPE obj, type, lbl` | Branch when an object has no GC head |
| `CSTRING reg, "text"`, `CSTRING_DUNDER reg, "name"` | Load the address of an inline `.rodata` string |
| `MODULE_ADD_FUNC impl, name_sym`, `MODULE_ADD_FUNC_KW` | Register a built-in function in the module dict in `r12`. Keyword arguments are rejected unless `_KW` |
| `ADD_FN name_sym, impl`, `ADD_FN_KW` | Register a method in the type dict in `rbx` |
| `ADD_FN_N name_sym, impl, min, max`, `ADD_FN_NK` | The same with arity checked at call time |
| `GEN_GETSET name_sym, getter`, `GEN_GETSET_RW name_sym, getter, setter` | Register a getset descriptor in the type dict in `rbx` |
| `CLINIC_SPEC label, "fname", posonly, minpos, maxpos, required, names...` | What a built-in takes. `clinic_bind` sorts a call with keywords into one slot per parameter and refuses it in CPython's words; use it instead of a loop over `kw_names_pending` |
| `type_add_slots(type, SL_* bits)` | Add the operators the type fills in as slots, `__repr__` or `__eq__` say, and stamp its dictionary; `src/methods/init_slots.asm` has the table for the core types |

### Hot and cold code

`COLD_BEGIN` and `COLD_END` bracket rarely-run code and move it to
`.text.unlikely`. Enter with a `jcc` from the hot path and leave with an
explicit `jmp` back; nothing may fall through either boundary.

Cold blocks do not nest. `COLD_END` returns to the file's section, not to an
enclosing block, and macros such as `V_PACK_I64` and the refcount macros
open a cold block of their own. Using one inside `COLD_BEGIN`/`COLD_END` is
an assembly error; put the cold arm in a function, or branch back to the hot
section first.

A macro that switches sections uses the bracketed `[section ...]` primitive
and returns with `__?SECT?__`, so it works in any code section. Never
hard-code `section .text` in a macro.

### Writing macros

- Guard a redundant `mov rdi, rdi` with `%ifnidni %1, rdi`.
- Declare the `extern` for any symbol the macro names.
- Document clobbers in the comment above the macro.

## Error handling

Only opcode handlers (`src/opcodes/` and `src/eval.asm`) may jump into the
unwinder. Every other function records an exception and returns its failure
sentinel, so each native frame releases what it owns.

| Docblock | Meaning | Caller checks with |
|----------|---------|-------------------|
| `;; Fails: 0` | `0` always means failure | `ERR_NULL .fail` |
| `;; Fails: 0?` | `0` with an exception pending means failure; `0` alone is a valid miss, `None`, or exhaustion | `ERR_PENDING .fail` |
| `;; Fails: -1` | `-1` with an exception pending means failure | `ERR_M1 .fail` |

- Check every call to a `Fails:` function within three instructions, or
  annotate the call with `; err: <reason>`.
- Put error labels at the bottom of the function and jump forward to them.
- A `0` return means two things under `Fails: 0?`: "declined" and "raised".
  Never treat a raise as a fallback; it swallows the exception.
- Ordinary code runs with no exception pending. Code that runs Python while
  one is in flight saves and restores it with `exc_fetch`/`exc_restore`.
  `make EXC_STRICT=1` traps on a stale pending exception.
- Type slots called indirectly follow the contracts in
  [DESIGN.md](../DESIGN.md#type-slot-failure-contracts).

### Unwind balance in handlers

Once a handler publishes, the unwinder decrefs every stack slot up to
`disp_sp`. A handler that pops operands and then raises follows exactly one
rule:

- **Rule A.** Do not decref the popped operand and do not republish `r13`;
  the unwinder releases it.
- **Rule B.** Decref or transfer the popped operand, then store `r13` to
  `disp_sp` (`PUBLISH_SP_VM`) before `RAISE`.

Mixing the two double-decrefs the slot.

## Inline caches

- **Guard on the type version, per attribute name.**
  `TYPE_FLAG_MRO_HAS_DATA_DESCR` is only a cheap negative pre-filter. Install
  sites ask `type_lookup_cached` and `attr_may_be_data_descr` about the
  specific name.
- **Re-check the callee on every hit.** A handler that pushes a frame
  directly checks at hit time that the callee is an exact `func_type`, the
  arity matches, and the code object is a plain function. `__code__` is
  mutable.
- **Back off only sites that can never hit**, such as `STORE_ATTR` on a fresh
  instance dict. Backoff on a polymorphic site that hits in
  streaks is a measured loss.
- **Fix every copy.** A specialized handler is a second copy of the generic
  logic; a fix applied to one shows the bug only on warm sites.
- **Confirm the specialization fires** under GDB, and test through one helper
  function called before and after the mutation so the warm site is
  exercised.

## Encoding

Prefer the shorter encoding when it is equivalent:

| Prefer | Over | Why |
|--------|------|-----|
| `xor eax, eax` | `mov rax, 0` | Shorter; breaks dependency chains |
| `test eax, eax` | `test rax, rax` | Shorter when 32 bits suffice |
| `test reg, reg` | `cmp reg, 0` | Shorter, same flags, macro-fuses |
| `mov eax, 5` | `mov rax, 5` | A 32-bit write zero-extends |
| `mov edi, edi` | `and rdi, 0xffffffff` | Same zero-extension |
| `lea` | `shl` + `add` | Preserves flags |
| `IS_TYPE` / `IS_OBJ_TYPE` / `CMP_SYM` | `lea tmp, [rel symbol]` + `cmp lhs, tmp` | One instruction, no scratch; an address is a 32-bit immediate (enforced by lint when `tmp` is dead) |

Lint enforces the first four. When live flags require the longer form,
annotate the line with `; lint: flags` and name the live flag.

Lint also rejects a `jmp` or `jcc` whose target is the next instruction.
Delete the jump when the code after it moves away.

## SIMD

The floor is x86-64-v2 with no runtime `cpuid` dispatch. Any x86-64-v2
instruction (SSE2 through SSE4.2, POPCNT, CMPXCHG16B, LAHF/SAHF) is allowed
when it proves itself in benchmarks, plus `tzcnt` on a value known to be
nonzero (pre-BMI1 CPUs decode it as `rep bsf`). No AVX or other v3/v4
instructions; `tests/binary_probe.py` rejects any instruction beyond v2.
See [x86-64.md](x86-64.md) for instruction-selection guidance.

- Use `movdqu`, never `movdqa`. Heap buffers are not 16-byte aligned.
- Run the vector loop only while `len >= 16`; finish with a scalar tail and
  never read past the buffer.
- Keep a scalar fast path for short inputs, and benchmark before changing a
  prologue.

## Compiler code

`src/compiler/` runs before any Python frame exists.

- Never call `raise_exception`, `SET_EXC`, or `FAIL`. Record the error with
  `comp_error()` and return `0`. Only `compile.asm` and `comperr.asm` install
  a pending exception.
- The first error wins. After `comp_error()` the parser continues in panic
  mode so loops terminate without overwriting the diagnostic.
- `CompUnit.names` and `.consts` hold borrowed references owned by the object
  arena; intern through `comp_intern_cstr` or `comp_intern_keep`.
- `r14` and `r15` are ordinary callee-saved registers here.

## Lint

`python3 src/compiler/lint.py` runs in `make check` and enforces most rules
in this guide: 32-bit field read/write widths, frame alignment, callee-saved
balance, named frame slots, rip-relative addressing, `Fails:` checks, the raise
wall, lazy publication, macro use, and the file-size cap. Each `check_*`
function's docstring states its rule, and a failure prints the fix.

- Lint's reach depends on structure. Keep `DEF_FUNC*` and `END_FUNC` at
  column 0 and give every function a matching `END_FUNC`.
- A new check needs a fixture in `tests/lint_selftest.py`.
- Opt-out annotations are for cases lint cannot judge; always state why:

| Annotation | Placement | Waives |
|------------|-----------|--------|
| `; lint: flags` | Instruction line | `check_flag_clobber` (deliberate flag-clobbering op) |
| `; lint: exported` | `DEF_FUNC*` line | `check_dead_exports` (symbol referenced via macro/external table) |
| `; lint: callee-saved` | `DEF_FUNC*` line | `check_callee_saved` (intentional non-standard register transfer) |
| `; lint: pushes=N` | `DEF_FUNC*` line | `check_frame_align` push count when pushes are untraceable |
| `; lint: aligned-entry` | `DEF_FUNC*` line | `check_frame_align` (entry `rsp` is 16-byte aligned, not `call`-aligned) |
| `; lint: mutable` | `.data` label line | `check_rodata_placement` (writable data without a local store) |
| `; lint: not-a-method` | `DEF_FUNC*` line | `check_method_naming` for helper functions in `src/methods/` |
| `; lint: raw-offset` | Instruction line | `check_frame_slots` for non-slot `[rbp - N]` buffer arithmetic |
| `; lint: keep-lea` | `lea`/`mov` line | `check_lea_redundant` when the `lea` cannot be folded |
| `; err: <reason>` | `call` line | `check_must_check` when a `Fails:` return is checked later or cannot fail |
