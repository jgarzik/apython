; pyo/code.asm - Code object type

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern exc_TypeError_type
extern exc_IndexError_type
extern exc_ValueError_type
extern exc_SystemError_type
extern set_exception
extern bool_true
extern bool_false
extern ap_free
extern ap_malloc
extern ap_memcpy
extern ap_memcmp
extern ap_memset
extern ap_strcmp
extern obj_decref
extern obj_incref
extern obj_richcompare_bool
extern type_type
extern obj_as_index
extern bytes_type
extern bytes_new
extern tuple_type
extern tuple_new
extern int_type
extern float_type
extern complex_type
extern frozenset_type
extern str_type
extern str_hash
; code objects are not GC-tracked (allocated by marshal via ap_malloc)

; --- code_new frame layout ---
CN_SPEC  equ 8
CN_CODE  equ 16
CN_FRAME equ 16             ; + 2 pushes = 32

;; ============================================================================
;; code_new(CodeSpec *spec) -> PyCodeObject*
;;
;; The runtime code-object constructor, used by the source compiler.  Mirrors
;; mdo_code (src/marshal.asm:850) field for field; the two are the only places
;; that build a PyCodeObject, and they must stay in step.
;;
;; Every object reference in the spec is STOLEN.  On the error path the caller
;; calls code_spec_clear(spec) instead, which releases exactly the same set.
;;
;; Two things the layout forces, both of which are silent if got wrong:
;;   - The bytecode lives INLINE at +128.  eval_frame does
;;     `lea rbx, [rax + PyCodeObject.co_code]`, so it cannot be a separate
;;     bytes object.  It must also be writable heap: the interpreter rewrites
;;     opcodes in place to specialize them (opcodes_build.asm:970 turns
;;     FOR_ITER into FOR_ITER_RANGE), so no two code objects may share it.
;;   - CODE_TAIL_PAD zero bytes follow it.  op_load_global writes eight bytes
;;     of inline cache at [rbx+2..rbx+7] and op_compare_op reads byte [rbx+2];
;;     either can sit on the last instruction of the object.
;; ============================================================================

;; No tp_clear.  Clearing co_consts is not something a code object can
;; survive: a generator suspended on it keeps the code alive through its frame,
;; and closing that generator later in the same collection -- gen_dealloc runs
;; its finally blocks -- re-enters eval_frame, which loads r14 from co_consts
;; and faulted on the NULL.  Nor does it break anything: co_consts holds
;; constants -- str, bytes, numbers, tuples, frozensets, other code objects --
;; none of which can refer back to the code, so a cycle through a code object
;; is always closed by a function, cell or dict, and their tp_clear breaks it.
;; CPython does not track code objects at all; tracking stays here so the
;; collector can see through co_consts, but nothing is torn down from under a
;; live frame.
;; code_new(rdi=spec) -> rax = PyCodeObject*

DEF_FUNC code_new, CN_FRAME
    push rbx
    push r12

    mov [rbp - CN_SPEC], rdi
    mov rbx, rdi                            ; rbx = spec

    ; ap_malloc(sizeof(header) + code_len + CODE_TAIL_PAD)
    mov rdi, [rbx + CodeSpec.code_len]
    add rdi, PyCodeObject.co_code + CODE_TAIL_PAD
    call ap_malloc                          ; fatal on OOM, never returns NULL
    mov r12, rax
    mov [rbp - CN_CODE], rax

    ; --- object header ---
    INIT_OBJ_RC r12
    lea rax, [rel code_type]
    mov [r12 + PyObject.ob_type], rax

    ; --- scalar fields ---
    mov eax, [rbx + CodeSpec.argcount]
    mov [r12 + PyCodeObject.co_argcount], eax
    mov eax, [rbx + CodeSpec.kwonlyargcount]
    mov [r12 + PyCodeObject.co_kwonlyargcount], eax
    mov eax, [rbx + CodeSpec.posonlyargcount]
    mov [r12 + PyCodeObject.co_posonlyargcount], eax
    mov eax, [rbx + CodeSpec.stacksize]
    mov [r12 + PyCodeObject.co_stacksize], eax
    mov eax, [rbx + CodeSpec.flags]
    mov [r12 + PyCodeObject.co_flags], eax
    mov eax, [rbx + CodeSpec.firstlineno]
    mov [r12 + PyCodeObject.co_firstlineno], eax
    mov dword [r12 + PyCodeObject.co_quickened], 0
    mov qword [r12 + PyCodeObject.co_monitoring], 0

    ; co_nlocals is DERIVED from the kinds, not taken from the spec: it is the
    ; number of CO_FAST_LOCAL slots, which is exactly len(co_varnames), and
    ; CPython guarantees the two agree.  Deriving it here is what makes that
    ; hold for a .pyc as well as for our own compiler -- 3.12's marshal does
    ; not store the count at all, and the spec's own field carried
    ; len(varnames), which over-counts a local a nested block captured.
    xor eax, eax
    mov rdx, [rbx + CodeSpec.localspluskinds]
    test rdx, rdx
    jz .nlocals_done
    mov rcx, [rdx + PyBytesObject.ob_size]
    xor esi, esi
.nlocals_scan:
    cmp rsi, rcx
    jae .nlocals_done
    test byte [rdx + PyBytesObject.data + rsi], CO_FAST_LOCAL
    jz .nlocals_next
    inc eax
.nlocals_next:
    inc rsi
    jmp .nlocals_scan
.nlocals_done:
    mov [r12 + PyCodeObject.co_nlocals], eax

    ; co_nlocalsplus is derived from the tuple, exactly as marshal derives it
    xor eax, eax
    mov rdx, [rbx + CodeSpec.localsplusnames]
    test rdx, rdx
    jz .no_lpnames
    mov eax, [rdx + PyVarObject.ob_size]
.no_lpnames:
    mov [r12 + PyCodeObject.co_nlocalsplus], eax

    ; --- object fields: references are stolen, so no INCREF ---
    mov rax, [rbx + CodeSpec.consts]
    mov [r12 + PyCodeObject.co_consts], rax
    mov rax, [rbx + CodeSpec.names]
    mov [r12 + PyCodeObject.co_names], rax
    mov rax, [rbx + CodeSpec.localsplusnames]
    mov [r12 + PyCodeObject.co_localsplusnames], rax
    mov rax, [rbx + CodeSpec.localspluskinds]
    mov [r12 + PyCodeObject.co_localspluskinds], rax
    mov rax, [rbx + CodeSpec.filename]
    mov [r12 + PyCodeObject.co_filename], rax
    mov rax, [rbx + CodeSpec.name]
    mov [r12 + PyCodeObject.co_name], rax
    mov rax, [rbx + CodeSpec.qualname]
    mov [r12 + PyCodeObject.co_qualname], rax
    mov rax, [rbx + CodeSpec.exceptiontable]
    mov [r12 + PyCodeObject.co_exceptiontable], rax
    mov rax, [rbx + CodeSpec.linetable]
    mov [r12 + PyCodeObject.co_linetable], rax

    ; --- bytecode, copied inline, then the zeroed tail ---
    mov rax, [rbx + CodeSpec.code_len]
    mov [r12 + PyCodeObject.co_code_len], eax

    lea rdi, [r12 + PyCodeObject.co_code]
    mov rsi, [rbx + CodeSpec.code_bytes]
    mov rdx, [rbx + CodeSpec.code_len]
    test rdx, rdx
    jz .no_code
    call ap_memcpy
.no_code:
    lea rdi, [r12 + PyCodeObject.co_code]
    add rdi, [rbx + CodeSpec.code_len]
    xor esi, esi
    mov edx, CODE_TAIL_PAD
    call ap_memset

    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_new

;; ============================================================================
;; code_spec_clear(rdi=spec) -> void
;; Release every object reference the spec holds and zero the slots.  This is
;; the single error path for a half-built spec: because code_new steals exactly
;; this set, "call code_new" and "call code_spec_clear" are the only two ways a
;; spec can be disposed of, and neither can double-free the other's references.
;; ============================================================================
DEF_FUNC code_spec_clear
    push rbx
    push r12
    mov rbx, rdi
    lea r12, [rbx + CodeSpec.consts]        ; first object slot
.loop:
    lea rax, [rbx + CodeSpec.linetable]
    cmp r12, rax
    ja .done
    mov rdi, [r12]
    test rdi, rdi
    jz .next
    mov qword [r12], 0
    call obj_decref
.next:
    add r12, 8
    jmp .loop
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_spec_clear

;; ============================================================================
;; code_dealloc(rdi=self) -> void
;; Free code object and decref contained objects
;; ============================================================================
DEF_FUNC_LOCAL code_dealloc, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    ; co_consts is a fat tuple — just DECREF it (tuple_dealloc handles elements)
    mov rdi, [rbx + PyCodeObject.co_consts]
    test rdi, rdi
    jz .skip_consts
    call obj_decref
.skip_consts:

    ; DECREF co_names
    mov rdi, [rbx + PyCodeObject.co_names]
    test rdi, rdi
    jz .skip_names
    call obj_decref
.skip_names:

    ; DECREF co_localsplusnames
    mov rdi, [rbx + PyCodeObject.co_localsplusnames]
    test rdi, rdi
    jz .skip_locals
    call obj_decref
.skip_locals:

    ; DECREF co_localspluskinds
    mov rdi, [rbx + PyCodeObject.co_localspluskinds]
    test rdi, rdi
    jz .skip_kinds
    call obj_decref
.skip_kinds:

    ; DECREF co_linetable
    mov rdi, [rbx + PyCodeObject.co_linetable]
    test rdi, rdi
    jz .skip_linetable
    call obj_decref
.skip_linetable:

    ; DECREF co_filename
    mov rdi, [rbx + PyCodeObject.co_filename]
    test rdi, rdi
    jz .skip_filename
    call obj_decref
.skip_filename:

    ; DECREF co_name
    mov rdi, [rbx + PyCodeObject.co_name]
    test rdi, rdi
    jz .skip_name
    call obj_decref
.skip_name:

    ; DECREF co_qualname
    mov rdi, [rbx + PyCodeObject.co_qualname]
    test rdi, rdi
    jz .skip_qualname
    call obj_decref
.skip_qualname:

    ; DECREF co_exceptiontable
    mov rdi, [rbx + PyCodeObject.co_exceptiontable]
    test rdi, rdi
    jz .skip_exc
    call obj_decref
.skip_exc:

    ; Free PEP 669 per-code monitoring state if attached
    cmp qword [rbx + PyCodeObject.co_monitoring], 0
    je .skip_monitoring
    mov rdi, rbx
    extern monitoring_code_dealloc
    call monitoring_code_dealloc
.skip_monitoring:

    ; Free the code object itself
    mov rdi, rbx
    call ap_free

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_dealloc

;; ============================================================================
;; ============================================================================
;; code_repr(rdi = PyCodeObject *self) -> rax = PyStrObject*
;; Fails: 0
;; Formats '<code object <co_name> at 0x<hex>, file "<co_filename>", line <N>>'.
;; ============================================================================
CDR_SELF  equ 8
CDR_BUF   equ 16
CDR_CAP   equ 24
CDR_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL code_repr, CDR_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CDR_SELF], rbx

    ; Compute required buffer capacity: len(co_name) + len(co_filename) + 96
    mov edx, 96
    mov rax, [rbx + PyCodeObject.co_name]
    test rax, rax
    jz .cr_no_name_len
    add rdx, [rax + PyStrObject.ob_size]
.cr_no_name_len:
    mov rax, [rbx + PyCodeObject.co_filename]
    test rax, rax
    jz .cr_no_fn_len
    add rdx, [rax + PyStrObject.ob_size]
.cr_no_fn_len:
    mov [rbp - CDR_CAP], rdx
    mov rdi, rdx
    call ap_malloc
    mov [rbp - CDR_BUF], rax

    ; Prepare snprintf arguments
    mov rdi, rax                ; buf
    mov rsi, [rbp - CDR_CAP]    ; cap
    CSTRING rdx, `<code object %s at 0x%lx, file "%s", line %d>`
    mov rcx, [rbx + PyCodeObject.co_name]
    test rcx, rcx
    jz .cr_qname
    lea rcx, [rcx + PyStrObject.data]
    jmp .cr_have_name
.cr_qname:
    CSTRING rcx, "???"
.cr_have_name:
    mov r8, rbx                 ; 0x%lx address
    mov r9, [rbx + PyCodeObject.co_filename]
    test r9, r9
    jz .cr_qfile
    lea r9, [r9 + PyStrObject.data]
    jmp .cr_have_file
.cr_qfile:
    CSTRING r9, "???"
.cr_have_file:
    mov eax, [rbx + PyCodeObject.co_firstlineno]
    test eax, eax
    jg .cr_have_line
    mov eax, -1                 ; CPython reports line -1 when co_firstlineno == 0
.cr_have_line:
    sub rsp, 16
    mov [rsp], rax              ; 7th arg: line number
    xor eax, eax
    extern snprintf
    call snprintf
    add rsp, 16

    mov rdi, [rbp - CDR_BUF]
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - CDR_BUF]
    call ap_free
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC code_repr

;; ============================================================================
;; code_getattr(PyCodeObject *self, PyObject *name) -> (rax, edx) or NULL
;; rdi = code object, rsi = name string

;; ============================================================================
;; code_names_of_kind(rdi = a code object, esi = a CO_FAST_* mask)
;;   -> rax = a new tuple of the co_localsplusnames whose kind has that bit,
;;      or 0 on an allocation failure
;;
;; This code object keeps ONE co_localsplusnames with a parallel
;; co_localspluskinds saying which of local, cell and free each entry is --
;; the 3.11 layout, and what the frame's localsplus is addressed by.  CPython
;; keeps three tuples and hands them out directly, so co_varnames,
;; co_cellvars and co_freevars are each a FILTER over the pair here.
;;
;; co_varnames answered the whole of co_localsplusnames, cells and frees
;; included -- `('a','b','z')` where CPython says `('a','b')` -- and the other
;; two were published in the type's dict by init_attrs and then refused as
;; "attribute is not readable", which is exactly what that file's own header
;; forbids.
;;
;; An entry may carry two bits: an argument a nested function captures is both
;; CO_FAST_LOCAL and CO_FAST_CELL, and CPython lists it in co_varnames and in
;; co_cellvars both.  A mask test rather than an equality is what gets that.
;; ============================================================================
CNK_CODE  equ 8
CNK_MASK  equ 16
CNK_TUP   equ 24
CNK_N     equ 32
CNK_FRAME equ 40            ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL code_names_of_kind, CNK_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - CNK_CODE], rdi
    mov [rbp - CNK_MASK], rsi

    ; Count first: a tuple is allocated at its final size.
    mov rbx, [rdi + PyCodeObject.co_localspluskinds]
    mov r12, [rdi + PyCodeObject.co_localsplusnames]
    xor r13d, r13d                  ; how many match
    test rbx, rbx
    jz .cnk_have_count
    test r12, r12
    jz .cnk_have_count
    mov rcx, [rbx + PyBytesObject.ob_size]
    xor edx, edx
.cnk_count:
    cmp rdx, rcx
    jae .cnk_have_count
    movzx eax, byte [rbx + PyBytesObject.data + rdx]
    test eax, [rbp - CNK_MASK]
    jz .cnk_count_next
    inc r13
.cnk_count_next:
    inc rdx
    jmp .cnk_count
.cnk_have_count:
    mov [rbp - CNK_N], r13

    mov rdi, r13
    call tuple_new
    test rax, rax
    jz .cnk_fail
    mov [rbp - CNK_TUP], rax
    cmp qword [rbp - CNK_N], 0
    je .cnk_done

    mov rbx, [rbp - CNK_CODE]
    mov r12, [rbx + PyCodeObject.co_localsplusnames]
    mov rbx, [rbx + PyCodeObject.co_localspluskinds]
    mov rax, [rbp - CNK_TUP]
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [r12 + PyTupleObject.ob_item]
    mov rcx, [rbx + PyBytesObject.ob_size]
    xor edx, edx
    xor r13d, r13d                  ; write index
.cnk_fill:
    cmp rdx, rcx
    jae .cnk_done
    movzx eax, byte [rbx + PyBytesObject.data + rdx]
    test eax, [rbp - CNK_MASK]
    jz .cnk_fill_next
    mov rax, [r9 + rdx*8]
    mov [r8 + r13*8], rax
    INCREF_V rax, rsi
    inc r13
.cnk_fill_next:
    inc rdx
    jmp .cnk_fill
.cnk_done:
    mov rax, [rbp - CNK_TUP]
    pop r13
    pop r12
    pop rbx
    leave
    ret
.cnk_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_names_of_kind

;; ============================================================================
;; code_getattr(rdi = a code object, rsi = the name) -> rax = a Value, owned,
;;     or 0 for "no such attribute"
;;
;; tp_getattr.  co_varnames, co_cellvars and co_freevars are filters over
;; co_localsplusnames (see code_names_of_kind); co_positions and co_lines are
;; methods; co_code is built on demand because the bytecode lives inside the
;; object; and everything else is a straight field read through
;; code_attr_table.
;; ============================================================================
CGA_TMP   equ 8             ; a table cursor or a result, across a call
CGA_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC code_getattr, CGA_FRAME
    push rbx
    push r12

    mov rbx, rdi            ; rbx = code
    mov r12, rsi            ; r12 = name

    ; Check for co_kwonlyargcount
    lea rdi, [rel co_attr_kwonlyargcount]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_kwonlyargcount

    ; Check for co_argcount
    lea rdi, [rel co_attr_argcount]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_argcount

    ; co_varnames, co_cellvars and co_freevars are each a FILTER over the one
    ; co_localsplusnames this code object keeps, by the parallel kinds string.
    lea rdi, [rel co_attr_varnames]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_varnames

    lea rdi, [rel co_attr_cellvars]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_cellvars

    lea rdi, [rel co_attr_freevars]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_freevars

    ; co_positions() is a method, not a field.
    lea rdi, [rel co_attr_positions]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_positions

    ; and so is co_lines(), which dis, trace and inspect all walk.
    lea rdi, [rel co_attr_lines]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_lines

    ; _varname_from_oparg(i), which is how dis names the operand of
    ; LOAD_FAST and its family: the oparg indexes co_localsplusnames, not
    ; co_varnames, so a cell or a free variable is reached by the same number.
    lea rdi, [rel co_attr_varname]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_varname

    ; co_code (and _co_code_adaptive, used by dis(..., adaptive=True)) returns
    ; a despecialized bytes copy of the code object's bytecode.
    lea rdi, [rel co_n_code]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_code
    lea rdi, [rel co_n_code_adaptive]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_code

    ; co_lnotab is the pre-3.10 line table, computed on demand from the
    ; modern one.  Deprecated since 3.12 and still read: coverage.py,
    ; some debuggers, and test_code itself.
    lea rdi, [rel co_n_lnotab]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_lnotab

    ; Check for replace
    lea rdi, [rel cr_attr_replace]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .return_replace

    ; Everything else is a straight field read.  Only three of the seventeen
    ; co_* were reachable from Python, which is most of what inspect,
    ; dataclasses and traceback formatting want from a code object.
    lea r8, [rel code_attr_table]
.cg_scan:
    mov rdi, [r8]                   ; name cstr, 0 terminates the table
    test rdi, rdi
    jz .cg_not_found
    mov [rbp - CGA_TMP], r8
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    mov r8, [rbp - CGA_TMP]
    test eax, eax
    jz .cg_found
    add r8, 24
    jmp .cg_scan

.cg_found:
    mov rcx, [r8 + 8]               ; byte offset into PyCodeObject
    mov rdx, [r8 + 16]              ; 0 = qword ptr, 1 = dword int
    test rdx, rdx
    jnz .cg_int_field
    mov rax, [rbx + rcx]
    test rax, rax
    jz .cg_none
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.cg_none:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.cg_int_field:
    movsxd rax, dword [rbx + rcx]
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.cg_not_found:
    ; Not found
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.return_replace:
    ; Bound too, for the same reason: `co.replace` names its own code object.
    call _get_co_replace_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.return_lnotab:
    CSTRING rdi, "co_lnotab is deprecated, use co_lines instead."
    extern deprecation_warn
    call deprecation_warn
    test eax, eax
    jz .return_lnotab_err
    mov rdi, rbx
    call code_build_lnotab
    pop r12
    pop rbx
    leave
    ret
.return_lnotab_err:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.return_code:
    lea rdi, [rbx + PyCodeObject.co_code]
    mov esi, [rbx + PyCodeObject.co_code_len]
    extern bytes_from_data
    call bytes_from_data
    mov [rbp - CGA_TMP], rax
    lea rdi, [rax + PyBytesObject.data]
    mov rsi, [rax + PyBytesObject.ob_size]
    call code_despecialize_buf
    mov rax, [rbp - CGA_TMP]
    pop r12
    pop rbx
    leave
    ret

.return_lines:
    call _get_co_lines_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.return_varname:
    call _get_varname_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.return_positions:
    ; A *bound* method: `code.co_positions()` and `f = code.co_positions`
    ; must both know which code object they belong to.
    call _get_co_positions_builtin
    mov rdi, rax
    mov rsi, rbx
    extern method_new
    call method_new
    pop r12
    pop rbx
    leave
    ret

.return_kwonlyargcount:
    movsxd rax, dword [rbx + PyCodeObject.co_kwonlyargcount]
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.return_argcount:
    movsxd rax, dword [rbx + PyCodeObject.co_argcount]
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.return_varnames:
    mov esi, CO_FAST_LOCAL
    jmp .return_of_kind
.return_cellvars:
    mov esi, CO_FAST_CELL
    jmp .return_of_kind
.return_freevars:
    mov esi, CO_FAST_FREE
.return_of_kind:
    mov rdi, rbx
    call code_names_of_kind
    test rax, rax
    jz .return_none
    pop r12
    pop rbx
    leave
    ret

.return_none:
    xor eax, eax
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_getattr

;; ============================================================================
;; code.co_positions() -> an iterator of (lineno, end_lineno, col, end_col)
;;
;; CPython's traceback.py calls this on every traceback entry, to underline
;; the failing expression.  This tree records lines and not columns yet (the
;; caret work is its own job), and CPython's own format allows None for a
;; missing column -- so what comes back is one (line, line, None, None) per
;; code unit, which is enough for traceback.py to run and gives it exactly
;; the information there is.
;;
;; Decode into a list using the ascending cursor, then return its iterator.
;; Fails: 0
;; ============================================================================
CPO_CODE  equ 8
CPO_LIST  equ 16
CPO_I     equ 24
CPO_N     equ 32
CPO_TUP   equ 40
; The four out-slots code_addr2location fills, ASCENDING from CPO_L0.
CPO_L0    equ 80            ; start line
CPO_L1    equ 72            ; end line
CPO_L2    equ 64            ; start column, or -1
CPO_L3    equ 56            ; end column, or -1
CPO_CUR   equ 120           ; the three-word resume cursor, ascending from here
CPO_FRAME equ 128           ; + 0 pushes = 128
DEF_FUNC_LOCAL code_method_co_positions, CPO_FRAME
    cmp rsi, 1                  ; bound, so self is the only argument
    jne .cpo_args
    mov rdi, [rdi]
    mov [rbp - CPO_CODE], rdi
    mov eax, [rdi + PyCodeObject.co_code_len]
    shr eax, 1                  ; code units, two bytes each
    mov [rbp - CPO_N], rax

    mov rdi, rax
    extern list_new
    call list_new
    test rax, rax
    jz .cpo_failed
    mov [rbp - CPO_LIST], rax
    mov qword [rbp - CPO_I], 0
    ; The walk asks about ascending offsets, so it carries a cursor: without
    ; one, every code unit rescans the whole line table and co_positions()
    ; costs the square of the code object's length.
    mov qword [rbp - CPO_CUR], 0
    mov qword [rbp - CPO_CUR + 8], 0
    mov qword [rbp - CPO_CUR + 16], 0

    ; Empty co_linetable yields no position entries (matches CPython).
    mov rax, [rbp - CPO_CODE]
    mov rax, [rax + PyCodeObject.co_linetable]
    test rax, rax
    jz .cpo_done
    cmp qword [rax + PyBytesObject.ob_size], 0
    je .cpo_done

.cpo_loop:
    mov rax, [rbp - CPO_I]
    cmp rax, [rbp - CPO_N]
    jge .cpo_done
    ; What a table miss should read as: line 0 and no columns.
    mov qword [rbp - CPO_L0], 0
    mov qword [rbp - CPO_L1], 0
    mov qword [rbp - CPO_L2], -1
    mov qword [rbp - CPO_L3], -1
    mov rdi, [rbp - CPO_CODE]
    mov rsi, rax
    lea rdx, [rbp - CPO_L0]
    lea rcx, [rbp - CPO_CUR]
    extern code_addr2location_at
    call code_addr2location_at

    mov edi, 4
    call tuple_new
    test rax, rax
    jz .cpo_drop
    mov [rbp - CPO_TUP], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    ; A -1 line is a NO_LOCATION entry, and CPython reports None for all
    ; four of its fields, not just the columns.
    mov rcx, [rbp - CPO_L0]
    test rcx, rcx
    jns .cpo_l0
    LOAD_NONE rcx
    jmp .cpo_l0_set
.cpo_l0:
    V_PACK_I64 rcx, r8
.cpo_l0_set:
    mov [rdx], rcx
    mov rcx, [rbp - CPO_L1]
    test rcx, rcx
    jns .cpo_l1
    LOAD_NONE rcx
    jmp .cpo_l1_set
.cpo_l1:
    V_PACK_I64 rcx, r8
.cpo_l1_set:
    mov [rdx + 8], rcx
    mov rcx, [rbp - CPO_L2]
    test rcx, rcx
    jns .cpo_c2
    LOAD_NONE rcx
    jmp .cpo_c2_set
.cpo_c2:
    V_PACK_I64 rcx, r8
.cpo_c2_set:
    mov [rdx + 16], rcx
    mov rcx, [rbp - CPO_L3]
    test rcx, rcx
    jns .cpo_c3
    LOAD_NONE rcx
    jmp .cpo_c3_set
.cpo_c3:
    V_PACK_I64 rcx, r8
.cpo_c3_set:
    mov [rdx + 24], rcx
    mov rax, [rbp - CPO_TUP]

    push rax
    sub rsp, 8
    mov rdi, [rbp - CPO_LIST]
    mov rsi, rax
    extern list_append
    call list_append          ; err: a list built here is not being sorted
    add rsp, 8
    pop rdi
    call obj_decref             ; list_append took its own reference
    inc qword [rbp - CPO_I]
    jmp .cpo_loop

.cpo_done:
    mov rdi, [rbp - CPO_LIST]
    call code_list_iterator
    leave
    ret
.cpo_drop:
    mov rdi, [rbp - CPO_LIST]
    call obj_decref
.cpo_failed:
    RET_NULL
    leave
    ret
.cpo_args:
    FAIL exc_TypeError_type, "co_positions() takes no arguments", .cpo_failed
END_FUNC code_method_co_positions

;; code_list_iterator(rdi = owned list) -> iterator, or 0
;; Transfer the temporary list to the iterator and consume our reference.
CLI_LIST  equ 8
CLI_ITER  equ 16
CLI_FRAME equ 16
DEF_FUNC_LOCAL code_list_iterator, CLI_FRAME
    mov [rbp - CLI_LIST], rdi
    extern list_iter_new
    call list_iter_new
    mov [rbp - CLI_ITER], rax
    mov rdi, [rbp - CLI_LIST]
    call obj_decref
    mov rax, [rbp - CLI_ITER]
    leave
    ret
END_FUNC code_list_iterator

section .rodata
align 8
; {name, offset, is_int} -- 0 name terminates
co_n_name:        db "co_name", 0
co_n_qualname:    db "co_qualname", 0
co_n_filename:    db "co_filename", 0
co_n_consts:      db "co_consts", 0
co_n_names:       db "co_names", 0
co_n_localsplusnames: db "co_localsplusnames", 0
co_n_firstlineno: db "co_firstlineno", 0
co_n_flags:       db "co_flags", 0
co_n_nlocals:     db "co_nlocals", 0
co_n_stacksize:   db "co_stacksize", 0
co_n_posonly:     db "co_posonlyargcount", 0
co_n_linetable:   db "co_linetable", 0
co_n_lnotab:      db "co_lnotab", 0
co_n_exctable:    db "co_exceptiontable", 0
co_n_code:        db "co_code", 0
co_n_code_adaptive: db "_co_code_adaptive", 0
align 8
code_attr_table:
    dq co_n_name,        PyCodeObject.co_name,        0
    dq co_n_qualname,    PyCodeObject.co_qualname,    0
    dq co_n_filename,    PyCodeObject.co_filename,    0
    dq co_n_consts,      PyCodeObject.co_consts,      0
    dq co_n_names,       PyCodeObject.co_names,       0
    dq co_n_localsplusnames, PyCodeObject.co_localsplusnames, 0
    dq co_n_firstlineno, PyCodeObject.co_firstlineno, 1
    dq co_n_flags,       PyCodeObject.co_flags,       1
    dq co_n_nlocals,     PyCodeObject.co_nlocals,     1
    dq co_n_stacksize,   PyCodeObject.co_stacksize,   1
    dq co_n_posonly,     PyCodeObject.co_posonlyargcount, 1
    dq co_n_linetable,   PyCodeObject.co_linetable,   0
    dq co_n_exctable,    PyCodeObject.co_exceptiontable, 0
    dq 0, 0, 0
section .text


section .rodata

co_attr_kwonlyargcount: db "co_kwonlyargcount", 0
co_attr_argcount:       db "co_argcount", 0
co_attr_varnames:       db "co_varnames", 0
co_attr_cellvars:       db "co_cellvars", 0
co_attr_freevars:       db "co_freevars", 0
code_type_name: db "code", 0

section .data
; code type object
align 8
global code_type
code_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type        ; ob_type
    dq code_type_name   ; tp_name
    dq PyCodeObject_size ; tp_basicsize
    dq code_dealloc     ; tp_dealloc
    dq code_repr        ; tp_repr
    dq code_repr        ; tp_str
    dq code_hash        ; tp_hash
    dq 0                ; tp_call
    dq code_getattr     ; tp_getattr
    dq 0                ; tp_setattr
    dq code_richcompare ; tp_richcompare
    dq 0                ; tp_iter
    dq 0                ; tp_iternext
    dq 0                ; tp_init
    dq code_type_new    ; tp_new
    dq 0                ; tp_as_number
    dq 0                ; tp_as_sequence
    dq 0                ; tp_as_mapping
    dq 0                ; tp_base
    dq 0                ; tp_dict
    dq 0                ; tp_mro
    dq TYPE_FLAG_FINAL | TYPE_FLAG_SHARDED_RC ; tp_flags
    dq 0                ; tp_bases
    dq 0                ; tp_traverse
    dq 0                ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set


section .rodata
;; The keyword names code.replace() takes, each with the CodeSpec field it
;; writes and how to read it.  Kinds: 0 int, 1 tuple, 2 str, 3 bytes, 4 the
;; bytecode itself, which is a length and a borrowed pointer rather than a
;; stored reference.
CRK_INT   equ 0
CRK_TUPLE equ 1
CRK_STR   equ 2
CRK_BYTES equ 3
CRK_CODE  equ 4

cr_n_argcount:       db "co_argcount", 0
cr_n_posonlyargcount: db "co_posonlyargcount", 0
cr_n_kwonlyargcount: db "co_kwonlyargcount", 0
cr_n_nlocals:        db "co_nlocals", 0
cr_n_stacksize:      db "co_stacksize", 0
cr_n_flags:          db "co_flags", 0
cr_n_firstlineno:    db "co_firstlineno", 0
cr_n_consts:         db "co_consts", 0
cr_n_names:          db "co_names", 0
cr_n_filename:       db "co_filename", 0
cr_n_name:           db "co_name", 0
cr_n_qualname:       db "co_qualname", 0
cr_n_linetable:      db "co_linetable", 0
cr_n_exceptiontable: db "co_exceptiontable", 0
cr_n_code:           db "co_code", 0

align 8
;; name, CodeSpec offset, kind
cr_field_table:
    dq cr_n_argcount,        CodeSpec.argcount,        CRK_INT
    dq cr_n_posonlyargcount, CodeSpec.posonlyargcount, CRK_INT
    dq cr_n_kwonlyargcount,  CodeSpec.kwonlyargcount,  CRK_INT
    dq cr_n_nlocals,         CodeSpec.nlocals,         CRK_INT
    dq cr_n_stacksize,       CodeSpec.stacksize,       CRK_INT
    dq cr_n_flags,           CodeSpec.flags,           CRK_INT
    dq cr_n_firstlineno,     CodeSpec.firstlineno,     CRK_INT
    dq cr_n_consts,          CodeSpec.consts,          CRK_TUPLE
    dq cr_n_names,           CodeSpec.names,           CRK_TUPLE
    dq cr_n_filename,        CodeSpec.filename,        CRK_STR
    dq cr_n_name,            CodeSpec.name,            CRK_STR
    dq cr_n_qualname,        CodeSpec.qualname,        CRK_STR
    dq cr_n_linetable,       CodeSpec.linetable,       CRK_BYTES
    dq cr_n_exceptiontable,  CodeSpec.exceptiontable,  CRK_BYTES
    dq cr_n_code,            0,                        CRK_CODE
    dq 0, 0, 0
CR_ROW equ 24

cr_attr_replace: db "replace", 0

section .bss
_co_positions_cache: resq 1
_co_lines_cache: resq 1
_co_replace_cache: resq 1
_varname_cache: resq 1

section .text

;; ============================================================================
;; _get_co_replace_builtin() -> rax = the one builtin behind code.replace
;;
;; Built on first use and kept: `co.replace` is a bound method made fresh for
;; each code object, but the callable underneath it is the same one.
;; ============================================================================
DEF_FUNC_LOCAL _get_co_replace_builtin
    mov rax, [rel _co_replace_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel code_method_replace]
    lea rsi, [rel cr_attr_replace]
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov [rel _co_replace_cache], rax
.ret:
    leave
    ret
END_FUNC _get_co_replace_builtin

;; ============================================================================
;; code_tuple_all_str(rdi = PyTupleObject*) -> rax = 0 or -1
;; Fails: -1
;; Verify every slot in a code-name tuple is a str, matching CPython's
;; intern_strings() check ("non-string found in code slot").
;; ============================================================================
DEF_FUNC_LOCAL code_tuple_all_str
    mov rcx, [rdi + PyTupleObject.ob_size]
    mov rdx, [rdi + PyTupleObject.ob_item]
    xor esi, esi
    lea r8, [rel str_type]
.ctas_loop:
    cmp rsi, rcx
    jae .ctas_ok
    mov rax, [rdx + rsi*8]
    V_TEST_PTR rax, r9
    ja .ctas_bad
    mov r9, [rax + PyObject.ob_type]
    cmp r9, r8
    je .ctas_next
    test qword [r9 + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .ctas_bad
.ctas_next:
    inc rsi
    jmp .ctas_loop
.ctas_ok:
    xor eax, eax
    leave
    ret
.ctas_bad:
    SET_EXC exc_SystemError_type, "non-string found in code slot"
    mov rax, -1
    leave
    ret
END_FUNC code_tuple_all_str

;; ============================================================================
;; code_find_str_in_tuple(rdi = tuple, rsi = str) -> rax = index or -1
;; ============================================================================
CFS_TUP   equ 8
CFS_STR   equ 16
CFS_LEN   equ 24
CFS_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL code_find_str_in_tuple, CFS_FRAME
    push rbx
    push r12
    mov [rbp - CFS_TUP], rdi
    mov [rbp - CFS_STR], rsi
    mov rax, [rsi + PyStrObject.ob_size]
    mov [rbp - CFS_LEN], rax
    xor ebx, ebx
    mov r12, [rdi + PyTupleObject.ob_size]
.cfs_loop:
    cmp rbx, r12
    jae .cfs_not_found
    mov rcx, [rbp - CFS_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdi, [rcx + rbx*8]
    mov rdx, [rbp - CFS_LEN]
    cmp [rdi + PyStrObject.ob_size], rdx
    jne .cfs_next
    lea rdi, [rdi + PyStrObject.data]
    mov rsi, [rbp - CFS_STR]
    lea rsi, [rsi + PyStrObject.data]
    call ap_memcmp
    test eax, eax
    jz .cfs_found
.cfs_next:
    inc rbx
    jmp .cfs_loop
.cfs_found:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.cfs_not_found:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_find_str_in_tuple

;; ============================================================================
;; code_build_localsplus(rdi = varnames, rsi = cellvars, rdx = freevars,
;;                       rcx = &out_kinds) -> rax = localsplusnames tuple
;; Fails: 0
;;
;; Merge (varnames, cellvars, freevars) into CPython 3.12's unified
;; (localsplusnames, localspluskinds), folding any cellvar that also appears
;; in varnames into CO_FAST_LOCAL | CO_FAST_CELL at its varnames slot.
;; ============================================================================
CBLP_VAR   equ 8
CBLP_CELL  equ 16
CBLP_FREE  equ 24
CBLP_OUTK  equ 32
CBLP_NAMES equ 40
CBLP_KINDS equ 48
CBLP_TOTAL equ 56
CBLP_OFF   equ 64
CBLP_FRAME equ 72                ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL code_build_localsplus, CBLP_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - CBLP_VAR], rdi
    mov [rbp - CBLP_CELL], rsi
    mov [rbp - CBLP_FREE], rdx
    mov [rbp - CBLP_OUTK], rcx

    call code_tuple_all_str
    ERR_M1 .cbl_fail
    mov rdi, [rbp - CBLP_CELL]
    call code_tuple_all_str
    ERR_M1 .cbl_fail
    mov rdi, [rbp - CBLP_FREE]
    call code_tuple_all_str
    ERR_M1 .cbl_fail

    ; Compute final nlocalsplus = nvar + (ncell - overlaps) + nfree
    mov rdi, [rbp - CBLP_VAR]
    mov rax, [rdi + PyTupleObject.ob_size]
    mov rdi, [rbp - CBLP_FREE]
    add rax, [rdi + PyTupleObject.ob_size]
    mov rdi, [rbp - CBLP_CELL]
    mov r12, [rdi + PyTupleObject.ob_size]
    add rax, r12
    mov [rbp - CBLP_TOTAL], rax

    xor ebx, ebx
.cbl_count_ov:
    cmp rbx, r12
    jae .cbl_alloc
    mov rdi, [rbp - CBLP_CELL]
    mov rdi, [rdi + PyTupleObject.ob_item]
    mov rsi, [rdi + rbx*8]
    mov rdi, [rbp - CBLP_VAR]
    call code_find_str_in_tuple
    test rax, rax
    js .cbl_ov_next
    dec qword [rbp - CBLP_TOTAL]
.cbl_ov_next:
    inc rbx
    jmp .cbl_count_ov

.cbl_alloc:
    mov rdi, [rbp - CBLP_TOTAL]
    call tuple_new
    mov [rbp - CBLP_NAMES], rax
    mov rdi, [rbp - CBLP_TOTAL]
    call bytes_new
    mov [rbp - CBLP_KINDS], rax

    ; 1. Copy varnames as CO_FAST_LOCAL
    mov qword [rbp - CBLP_OFF], 0
    mov rdi, [rbp - CBLP_VAR]
    mov r12, [rdi + PyTupleObject.ob_size]
    xor ebx, ebx
.cbl_copy_var:
    cmp rbx, r12
    jae .cbl_copy_cell_init
    mov rax, [rbp - CBLP_VAR]
    mov rax, [rax + PyTupleObject.ob_item]
    mov r13, [rax + rbx*8]
    mov rdi, r13
    call obj_incref
    mov rcx, [rbp - CBLP_OFF]
    mov rax, [rbp - CBLP_NAMES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov [rax + rcx*8], r13
    mov rax, [rbp - CBLP_KINDS]
    mov byte [rax + PyBytesObject.data + rcx], CO_FAST_LOCAL
    inc qword [rbp - CBLP_OFF]
    inc rbx
    jmp .cbl_copy_var

    ; 2. Merge or append cellvars as CO_FAST_CELL
.cbl_copy_cell_init:
    mov rdi, [rbp - CBLP_CELL]
    mov r12, [rdi + PyTupleObject.ob_size]
    xor ebx, ebx
.cbl_copy_cell:
    cmp rbx, r12
    jae .cbl_copy_free_init
    mov rax, [rbp - CBLP_CELL]
    mov rax, [rax + PyTupleObject.ob_item]
    mov r13, [rax + rbx*8]
    mov rdi, [rbp - CBLP_VAR]
    mov rsi, r13
    call code_find_str_in_tuple
    test rax, rax
    js .cbl_cell_append
    mov rcx, [rbp - CBLP_KINDS]
    or byte [rcx + PyBytesObject.data + rax], CO_FAST_CELL
    jmp .cbl_cell_next
.cbl_cell_append:
    mov rdi, r13
    call obj_incref
    mov rcx, [rbp - CBLP_OFF]
    mov rax, [rbp - CBLP_NAMES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov [rax + rcx*8], r13
    mov rax, [rbp - CBLP_KINDS]
    mov byte [rax + PyBytesObject.data + rcx], CO_FAST_CELL
    inc qword [rbp - CBLP_OFF]
.cbl_cell_next:
    inc rbx
    jmp .cbl_copy_cell

    ; 3. Append freevars as CO_FAST_FREE
.cbl_copy_free_init:
    mov rdi, [rbp - CBLP_FREE]
    mov r12, [rdi + PyTupleObject.ob_size]
    xor ebx, ebx
.cbl_copy_free:
    cmp rbx, r12
    jae .cbl_done
    mov rax, [rbp - CBLP_FREE]
    mov rax, [rax + PyTupleObject.ob_item]
    mov r13, [rax + rbx*8]
    mov rdi, r13
    call obj_incref
    mov rcx, [rbp - CBLP_OFF]
    mov rax, [rbp - CBLP_NAMES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov [rax + rcx*8], r13
    mov rax, [rbp - CBLP_KINDS]
    mov byte [rax + PyBytesObject.data + rcx], CO_FAST_FREE
    inc qword [rbp - CBLP_OFF]
    inc rbx
    jmp .cbl_copy_free

.cbl_done:
    mov rcx, [rbp - CBLP_OUTK]
    mov rax, [rbp - CBLP_KINDS]
    mov [rcx], rax
    mov rax, [rbp - CBLP_NAMES]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.cbl_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_build_localsplus

;; ============================================================================
;; code_validate_spec(rdi = CodeSpec*, rsi = varnames_len) -> rax = 0 or -1
;; Fails: -1
;; Check non-negative integer fields and co_nlocals == len(co_varnames).
;; ============================================================================
DEF_FUNC_LOCAL code_validate_spec
    cmp dword [rdi + CodeSpec.argcount], 0
    jl .cvs_neg
    cmp dword [rdi + CodeSpec.posonlyargcount], 0
    jl .cvs_neg
    cmp dword [rdi + CodeSpec.kwonlyargcount], 0
    jl .cvs_neg
    cmp dword [rdi + CodeSpec.nlocals], 0
    jl .cvs_neg
    cmp dword [rdi + CodeSpec.stacksize], 0
    jl .cvs_neg
    cmp dword [rdi + CodeSpec.flags], 0
    jl .cvs_neg
    cmp dword [rdi + CodeSpec.firstlineno], 0
    jl .cvs_neg
    movsxd rax, dword [rdi + CodeSpec.nlocals]
    cmp rax, rsi
    jne .cvs_nlocals
    xor eax, eax
    leave
    ret
.cvs_neg:
    SET_EXC exc_ValueError_type, "code: integer field must be non-negative"
    mov rax, -1
    leave
    ret
.cvs_nlocals:
    SET_EXC exc_ValueError_type, "code: co_nlocals != len(co_varnames)"
    mov rax, -1
    leave
    ret
END_FUNC code_validate_spec

;; ============================================================================
;; code_sanitize_user_code(rdi = PyCodeObject*) -> void
;; Rewrite any specialized opcode (cd_base_op[op] != 0) in user-supplied
;; bytecode to sentinel 255 (carrying the original opcode in its oparg) so
;; execution raises SystemError("unknown opcode <n>") instead of entering an
;; inline-cache handler with attacker-controlled CACHE bytes.
;; ============================================================================
DEF_FUNC_LOCAL code_sanitize_user_code
    mov esi, [rdi + PyCodeObject.co_code_len]
    lea rdi, [rdi + PyCodeObject.co_code]
    lea r9, [rel cd_base_op]
    xor ecx, ecx
.csu_loop:
    lea rdx, [rcx + 2]
    cmp rdx, rsi
    ja .csu_done
    movzx r8d, byte [rdi + rcx]
    cmp byte [r9 + r8], 0
    je .csu_next
    mov byte [rdi + rcx], 255
    mov byte [rdi + rcx + 1], r8b
.csu_next:
    add rcx, 2
    jmp .csu_loop
.csu_done:
    leave
    ret
END_FUNC code_sanitize_user_code

;; ============================================================================
;; code_hash(rdi = PyCodeObject*) -> rax = int64 hash (never -1)
;; ============================================================================
CH_CODE  equ 8
CH_FRAME equ 16                 ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL code_hash, CH_FRAME
    mov [rbp - CH_CODE], rdi
    mov rdi, [rdi + PyCodeObject.co_name]
    call str_hash
    mov rcx, [rbp - CH_CODE]
    movsxd rdx, dword [rcx + PyCodeObject.co_argcount]
    xor rax, rdx
    imul rax, rax, 1000003
    movsxd rdx, dword [rcx + PyCodeObject.co_posonlyargcount]
    xor rax, rdx
    imul rax, rax, 1000003
    movsxd rdx, dword [rcx + PyCodeObject.co_kwonlyargcount]
    xor rax, rdx
    imul rax, rax, 1000003
    movsxd rdx, dword [rcx + PyCodeObject.co_nlocals]
    xor rax, rdx
    imul rax, rax, 1000003
    movsxd rdx, dword [rcx + PyCodeObject.co_flags]
    xor rax, rdx
    imul rax, rax, 1000003
    movsxd rdx, dword [rcx + PyCodeObject.co_firstlineno]
    xor rax, rdx
    ; Mix despecialized bytecode (base_op, oparg) skipping inline cache words
    xor esi, esi
    movsxd r10, dword [rcx + PyCodeObject.co_code_len]
    lea r8, [rel cd_base_op]
    extern op_meta
    lea r9, [rel op_meta]
.ch_code_loop:
    lea rdx, [rsi + 2]
    cmp rdx, r10
    ja .ch_code_done
    movzx edx, byte [rcx + PyCodeObject.co_code + rsi]
    movzx r11d, byte [r8 + rdx]
    test r11d, r11d
    cmovnz edx, r11d
    imul rax, rax, 1000003
    xor rax, rdx
    movzx r11d, byte [rcx + PyCodeObject.co_code + rsi + 1]
    imul rax, rax, 1000003
    xor rax, r11
    movzx edx, byte [r9 + rdx*4]        ; cache word count at op_meta[op].cache (+0)
    inc edx
    shl edx, 1
    add rsi, rdx
    jmp .ch_code_loop
.ch_code_done:
    cmp rax, -1
    jne .ch_ok
    mov rax, -2
.ch_ok:
    leave
    ret
END_FUNC code_hash

;; ============================================================================
;; code_const_equal(rdi = a, rsi = b) -> rax = 1 eq, 0 ne, -1 err
;; Fails: -1
;; Type-strict constant equality for code_richcompare (matching CPython's
;; _PyCode_ConstantKey: distinguishes 0/0.0, +0.0/-0.0, 0j/-0j, str/bytes,
;; and recurses into tuples and frozensets).
;; ============================================================================
CCE_A     equ 8
CCE_B     equ 16
CCE_I     equ 24
CCE_N     equ 32
CCE_M     equ 48
CCE_HASH  equ 56
CCE_FRAME equ 64                ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL code_const_equal, CCE_FRAME
    push rbx
    push r12
    mov [rbp - CCE_A], rdi
    mov [rbp - CCE_B], rsi

    ; Exact type of a -> rax
    V_TEST_PTR rdi, rcx
    jbe .a_ptr
    V_IS_INT rdi, rcx
    jae .a_int
    lea rax, [rel float_type]
    jmp .a_done
.a_int:
    lea rax, [rel int_type]
    jmp .a_done
.a_ptr:
    mov rax, [rdi + PyObject.ob_type]
.a_done:

    ; Exact type of b -> rdx
    V_TEST_PTR rsi, rcx
    jbe .b_ptr
    V_IS_INT rsi, rcx
    jae .b_int
    lea rdx, [rel float_type]
    jmp .b_done
.b_int:
    lea rdx, [rel int_type]
    jmp .b_done
.b_ptr:
    mov rdx, [rsi + PyObject.ob_type]
.b_done:

    cmp rax, rdx
    jne .ne

    IS_TYPE rax, float_type
    jne .not_float
    cmp rdi, rsi
    je .eq                      ; a NaN is itself and no other
    V_FLOAT_BITS_OR rdi, rcx, .ne
    V_FLOAT_BITS_OR rsi, rcx, .ne
    cmp rdi, rsi
    jne .ne
    movq xmm0, rdi
    ucomisd xmm0, xmm0
    jp .ne
    jmp .eq

.not_float:
    IS_TYPE rax, complex_type
    jne .not_complex
    mov rax, [rdi + PyComplexObject.cval_real]
    cmp rax, [rsi + PyComplexObject.cval_real]
    jne .ne
    movq xmm0, rax
    ucomisd xmm0, xmm0
    jp .ne
    mov rax, [rdi + PyComplexObject.cval_imag]
    cmp rax, [rsi + PyComplexObject.cval_imag]
    jne .ne
    movq xmm0, rax
    ucomisd xmm0, xmm0
    jp .ne
    jmp .eq

.not_complex:
    cmp rdi, rsi
    je .eq

    IS_TYPE rax, tuple_type
    jne .not_tuple
    mov rcx, [rdi + PyTupleObject.ob_size]
    cmp rcx, [rsi + PyTupleObject.ob_size]
    jne .ne
    mov [rbp - CCE_N], rcx
    xor ebx, ebx
.tup_loop:
    cmp rbx, [rbp - CCE_N]
    jae .eq
    mov rax, [rbp - CCE_A]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    mov rax, [rbp - CCE_B]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rsi, [rax + rbx*8]
    call code_const_equal       ; err: -1 handled below
    test rax, rax
    jl .err
    je .ne
    inc rbx
    jmp .tup_loop

.not_tuple:
    IS_TYPE rax, frozenset_type
    jne .generic
    mov rcx, [rdi + PyDictObject.ob_size]
    cmp rcx, [rsi + PyDictObject.ob_size]
    jne .ne
    mov rax, [rdi + PyDictObject.capacity]
    mov [rbp - CCE_N], rax
    mov rax, [rsi + PyDictObject.capacity]
    mov [rbp - CCE_M], rax
    xor ebx, ebx
.fs_outer:
    cmp rbx, [rbp - CCE_N]
    jae .eq
    mov rax, [rbp - CCE_A]
    mov rax, [rax + PyDictObject.entries]
    mov rcx, rbx
    shl rcx, 4
    add rax, rcx
    mov rdx, [rax + SET_ENTRY_KEY]
    test rdx, rdx
    jz .fs_outer_next
    mov rcx, [rax + SET_ENTRY_HASH]
    mov [rbp - CCE_HASH], rcx
    mov [rbp - CCE_I], rdx
    xor r12d, r12d
.fs_inner:
    cmp r12, [rbp - CCE_M]
    jae .ne
    mov rax, [rbp - CCE_B]
    mov rax, [rax + PyDictObject.entries]
    mov rcx, r12
    shl rcx, 4
    add rax, rcx
    mov rsi, [rax + SET_ENTRY_KEY]
    test rsi, rsi
    jz .fs_inner_next
    mov rcx, [rax + SET_ENTRY_HASH]
    cmp rcx, [rbp - CCE_HASH]
    jne .fs_inner_next
    mov rdi, [rbp - CCE_I]
    call code_const_equal       ; err: -1 handled below
    test rax, rax
    jl .err
    jnz .fs_outer_next
.fs_inner_next:
    inc r12
    jmp .fs_inner
.fs_outer_next:
    inc rbx
    jmp .fs_outer

.generic:
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled below
    test rax, rax
    jl .err
    jz .ne
.eq:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.ne:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.err:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_const_equal

;; ============================================================================
;; code_richcompare(rdi = left, rsi = right, edx = op) -> rax = Value or 0
;; Fails: 0?
;; Structural equality for code objects (despecializing bytecode opcodes).
;; ============================================================================
CRC_LEFT  equ 8
CRC_RIGHT equ 16
CRC_OP    equ 24
CRC_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL code_richcompare, CRC_FRAME
    push rbx
    push r12
    cmp edx, PY_EQ
    je .crc_op_ok
    cmp edx, PY_NE
    je .crc_op_ok
    xor eax, eax                ; NotImplemented
    pop r12
    pop rbx
    leave
    ret
.crc_op_ok:
    V_TEST_PTR rsi, rax
    ja .crc_notimpl
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, code_type
    jne .crc_notimpl

    mov [rbp - CRC_LEFT], rdi
    mov [rbp - CRC_RIGHT], rsi
    mov [rbp - CRC_OP], edx
    cmp rdi, rsi
    je .crc_equal

    ; Scalar fields
    mov eax, [rdi + PyCodeObject.co_argcount]
    cmp eax, [rsi + PyCodeObject.co_argcount]
    jne .crc_notequal
    mov eax, [rdi + PyCodeObject.co_posonlyargcount]
    cmp eax, [rsi + PyCodeObject.co_posonlyargcount]
    jne .crc_notequal
    mov eax, [rdi + PyCodeObject.co_kwonlyargcount]
    cmp eax, [rsi + PyCodeObject.co_kwonlyargcount]
    jne .crc_notequal
    mov eax, [rdi + PyCodeObject.co_nlocals]
    cmp eax, [rsi + PyCodeObject.co_nlocals]
    jne .crc_notequal
    mov eax, [rdi + PyCodeObject.co_flags]
    cmp eax, [rsi + PyCodeObject.co_flags]
    jne .crc_notequal
    mov eax, [rdi + PyCodeObject.co_firstlineno]
    cmp eax, [rsi + PyCodeObject.co_firstlineno]
    jne .crc_notequal
    mov eax, [rdi + PyCodeObject.co_code_len]
    cmp eax, [rsi + PyCodeObject.co_code_len]
    jne .crc_notequal

    ; Compare despecialized bytecode (skip inline cache words)
    mov rbx, rdi
    mov r12, rsi
    xor ecx, ecx
    movsxd r10, dword [rbx + PyCodeObject.co_code_len]
    lea r8, [rel cd_base_op]
    lea r9, [rel op_meta]
.crc_code_loop:
    lea rax, [rcx + 2]
    cmp rax, r10
    ja .crc_code_eq
    movzx eax, byte [rbx + PyCodeObject.co_code + rcx]
    movzx r11d, byte [r8 + rax]
    test r11d, r11d
    cmovnz eax, r11d
    movzx edx, byte [r12 + PyCodeObject.co_code + rcx]
    movzx r11d, byte [r8 + rdx]
    test r11d, r11d
    cmovnz edx, r11d
    cmp eax, edx
    jne .crc_notequal
    movzx r11d, byte [rbx + PyCodeObject.co_code + rcx + 1]
    movzx edx, byte [r12 + PyCodeObject.co_code + rcx + 1]
    cmp r11d, edx
    jne .crc_notequal
    movzx edx, byte [r9 + rax*4]        ; cache word count at op_meta[op].cache (+0)
    inc edx
    shl edx, 1
    add rcx, rdx
    jmp .crc_code_loop

.crc_code_eq:
    ; Compare co_name, co_names, co_localsplusnames, co_localspluskinds, co_consts
    mov rdi, [rbx + PyCodeObject.co_name]
    mov rsi, [r12 + PyCodeObject.co_name]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    test rax, rax
    jl .crc_err
    je .crc_notequal

    mov rdi, [rbx + PyCodeObject.co_names]
    mov rsi, [r12 + PyCodeObject.co_names]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    test rax, rax
    jl .crc_err
    je .crc_notequal

    mov rdi, [rbx + PyCodeObject.co_localsplusnames]
    mov rsi, [r12 + PyCodeObject.co_localsplusnames]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    test rax, rax
    jl .crc_err
    je .crc_notequal

    mov rdi, [rbx + PyCodeObject.co_localspluskinds]
    mov rsi, [r12 + PyCodeObject.co_localspluskinds]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    test rax, rax
    jl .crc_err
    je .crc_notequal

    mov rdi, [rbx + PyCodeObject.co_consts]
    mov rsi, [r12 + PyCodeObject.co_consts]
    call code_const_equal       ; err: -1 handled below
    test rax, rax
    jl .crc_err
    je .crc_notequal

    mov rdi, [rbx + PyCodeObject.co_linetable]
    mov rsi, [r12 + PyCodeObject.co_linetable]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    test rax, rax
    jl .crc_err
    je .crc_notequal

    mov rdi, [rbx + PyCodeObject.co_exceptiontable]
    mov rsi, [r12 + PyCodeObject.co_exceptiontable]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    test rax, rax
    jl .crc_err
    je .crc_notequal

.crc_equal:
    cmp dword [rbp - CRC_OP], PY_EQ
    je .crc_ret_true
    jmp .crc_ret_false
.crc_notequal:
    cmp dword [rbp - CRC_OP], PY_NE
    je .crc_ret_true
.crc_ret_false:
    lea rax, [rel bool_false]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.crc_ret_true:
    lea rax, [rel bool_true]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.crc_notimpl:
.crc_err:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_richcompare

;; ============================================================================
;; code_type_new(rdi = type, rsi = args, rdx = nargs) -> rax = PyCodeObject*
;; Fails: 0
;; types.CodeType(argcount, posonlyargcount, kwonlyargcount, nlocals, stacksize,
;;                flags, codestring, constants, names, varnames, filename, name,
;;                qualname, firstlineno, linetable, exceptiontable=b'',
;;                freevars=(), cellvars=())
;; ============================================================================
CTN_ARGS  equ 8
CTN_NARGS equ 16
CTN_FREE  equ 24                ; temp empty tuple if omitted
CTN_CELL  equ 32                ; temp empty tuple if omitted
CTN_EXCTB equ 40                ; temp empty bytes if omitted
CTN_KINDS equ 48
CTN_RES   equ 56                ; the new code object, across its sanitize
CTN_SPEC  equ 56 + CodeSpec_size
CTN_FRAME equ ((CTN_SPEC + 15) / 16) * 16 + 8   ; + 3 pushes = 16-aligned
DEF_FUNC_LOCAL code_type_new, CTN_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - CTN_ARGS], rsi
    mov [rbp - CTN_NARGS], rdx
    mov qword [rbp - CTN_FREE], 0
    mov qword [rbp - CTN_CELL], 0
    mov qword [rbp - CTN_EXCTB], 0

    cmp rdx, 15
    jl .ctn_arity
    cmp rdx, 18
    jg .ctn_arity

    lea rdi, [rbp - CTN_SPEC]
    xor esi, esi
    mov edx, CodeSpec_size
    call ap_memset

    mov rbx, [rbp - CTN_ARGS]
    lea r12, [rbp - CTN_SPEC]

    ; 0..5: argcount, posonlyargcount, kwonlyargcount, nlocals, stacksize, flags
    mov rdi, [rbx + 0*8]
    call obj_as_index
    ERR_M1 .ctn_fail_spec
    mov [r12 + CodeSpec.argcount], eax

    mov rdi, [rbx + 1*8]
    call obj_as_index
    ERR_M1 .ctn_fail_spec
    mov [r12 + CodeSpec.posonlyargcount], eax

    mov rdi, [rbx + 2*8]
    call obj_as_index
    ERR_M1 .ctn_fail_spec
    mov [r12 + CodeSpec.kwonlyargcount], eax

    mov rdi, [rbx + 3*8]
    call obj_as_index
    ERR_M1 .ctn_fail_spec
    mov [r12 + CodeSpec.nlocals], eax

    mov rdi, [rbx + 4*8]
    call obj_as_index
    ERR_M1 .ctn_fail_spec
    mov [r12 + CodeSpec.stacksize], eax

    mov rdi, [rbx + 5*8]
    call obj_as_index
    ERR_M1 .ctn_fail_spec
    mov [r12 + CodeSpec.flags], eax

    ; 13: firstlineno
    mov rdi, [rbx + 13*8]
    call obj_as_index
    ERR_M1 .ctn_fail_spec
    mov [r12 + CodeSpec.firstlineno], eax

    ; 6: codestring (bytes)
    mov rdi, [rbx + 6*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    jne .ctn_bad_type
    lea rax, [rdi + PyBytesObject.data]
    mov [r12 + CodeSpec.code_bytes], rax
    mov rax, [rdi + PyBytesObject.ob_size]
    mov [r12 + CodeSpec.code_len], rax

    ; 7: constants (tuple), 8: names (tuple), 9: varnames (tuple)
    mov rdi, [rbx + 7*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rdi, tuple_type
    jne .ctn_bad_type
    mov [r12 + CodeSpec.consts], rdi
    call obj_incref

    mov rdi, [rbx + 8*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rdi, tuple_type
    jne .ctn_bad_type
    mov [r12 + CodeSpec.names], rdi
    call obj_incref

    mov rdi, [rbx + 9*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rdi, tuple_type
    jne .ctn_bad_type

    ; 10: filename (str), 11: name (str), 12: qualname (str)
    mov rdi, [rbx + 10*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rdi, str_type
    jne .ctn_bad_type
    mov [r12 + CodeSpec.filename], rdi
    call obj_incref

    mov rdi, [rbx + 11*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rdi, str_type
    jne .ctn_bad_type
    mov [r12 + CodeSpec.name], rdi
    call obj_incref

    mov rdi, [rbx + 12*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rdi, str_type
    jne .ctn_bad_type
    mov [r12 + CodeSpec.qualname], rdi
    call obj_incref

    ; 14: linetable (bytes)
    mov rdi, [rbx + 14*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rdi, bytes_type
    jne .ctn_bad_type
    mov [r12 + CodeSpec.linetable], rdi
    call obj_incref

    ; 15: exceptiontable (optional bytes, default b'')
    cmp qword [rbp - CTN_NARGS], 16
    jl .ctn_default_exctb
    mov rdi, [rbx + 15*8]
    V_TEST_PTR rdi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rdi, bytes_type
    jne .ctn_bad_type
    mov [r12 + CodeSpec.exceptiontable], rdi
    call obj_incref
    jmp .ctn_get_free
.ctn_default_exctb:
    xor edi, edi
    call bytes_new
    mov [r12 + CodeSpec.exceptiontable], rax

.ctn_get_free:
    ; 16: freevars (optional tuple, default ())
    cmp qword [rbp - CTN_NARGS], 17
    jl .ctn_default_free
    mov r13, [rbx + 16*8]
    V_TEST_PTR r13, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE r13, tuple_type
    jne .ctn_bad_type
    jmp .ctn_get_cell
.ctn_default_free:
    xor edi, edi
    call tuple_new
    mov [rbp - CTN_FREE], rax
    mov r13, rax

.ctn_get_cell:
    ; 17: cellvars (optional tuple, default ())
    cmp qword [rbp - CTN_NARGS], 18
    jl .ctn_default_cell
    mov rsi, [rbx + 17*8]
    V_TEST_PTR rsi, rax
    ja .ctn_bad_type
    IS_OBJ_TYPE rsi, tuple_type
    jne .ctn_bad_type
    jmp .ctn_validate
.ctn_default_cell:
    xor edi, edi
    call tuple_new
    mov [rbp - CTN_CELL], rax
    mov rsi, rax

.ctn_validate:
    push rsi                    ; save cellvars
    sub rsp, 8
    mov rdi, r12
    mov rax, [rbx + 9*8]        ; varnames
    mov rsi, [rax + PyTupleObject.ob_size]
    call code_validate_spec
    add rsp, 8
    pop rsi
    ERR_M1 .ctn_fail_spec

    mov rdi, [rbx + 9*8]        ; varnames
    ; rsi = cellvars
    mov rdx, r13                ; freevars
    lea rcx, [rbp - CTN_KINDS]
    call code_build_localsplus
    ERR_NULL .ctn_fail_spec
    mov [r12 + CodeSpec.localsplusnames], rax
    mov rax, [rbp - CTN_KINDS]
    mov [r12 + CodeSpec.localspluskinds], rax

    ; Release any temporary default empty tuples before building
    mov rdi, [rbp - CTN_FREE]
    test rdi, rdi
    jz .ctn_no_tmp_free
    mov qword [rbp - CTN_FREE], 0
    call obj_decref
.ctn_no_tmp_free:
    mov rdi, [rbp - CTN_CELL]
    test rdi, rdi
    jz .ctn_build
    mov qword [rbp - CTN_CELL], 0
    call obj_decref

.ctn_build:
    mov rdi, r12
    xor esi, esi
    call code_audit_new
    ERR_M1 .ctn_fail_spec
    mov rdi, r12
    call code_new
    mov [rbp - CTN_RES], rax
    mov rdi, rax
    call code_sanitize_user_code
    mov rax, [rbp - CTN_RES]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ctn_arity:
    SET_EXC exc_TypeError_type, "code() takes 15 to 18 positional arguments"
    jmp .ctn_fail_raw
.ctn_bad_type:
    SET_EXC exc_TypeError_type, "code() argument has wrong type"
.ctn_fail_spec:
    mov rdi, [rbp - CTN_FREE]
    test rdi, rdi
    jz .ctn_f1
    call obj_decref
.ctn_f1:
    mov rdi, [rbp - CTN_CELL]
    test rdi, rdi
    jz .ctn_f2
    call obj_decref
.ctn_f2:
    lea rdi, [rbp - CTN_SPEC]
    call code_spec_clear
.ctn_fail_raw:
    xor eax, eax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_type_new

;; ============================================================================
;; code_method_replace(args, nargs)
;;   -> rax = a new PyCodeObject with some fields changed, rdx = heap ptr
;;
;; Every argument is keyword-only, as CPython's is; what is not named is
;; copied.  Supports co_varnames, co_freevars, and co_cellvars by rebuilding
;; (co_localsplusnames, co_localspluskinds) through code_build_localsplus.
;; Fails: 0
;; ============================================================================
CR_ARGS      equ 8
CR_NARGS     equ 16
CR_KW        equ 24
CR_NKW       equ 32
CR_I         equ 40
CR_SRC       equ 48
CR_OFF       equ 56          ; the CodeSpec offset the current keyword writes
CR_VARNAMES  equ 64          ; user-supplied co_varnames tuple (borrowed) or 0
CR_CELLVARS  equ 72          ; user-supplied co_cellvars tuple (borrowed) or 0
CR_FREEVARS  equ 80          ; user-supplied co_freevars tuple (borrowed) or 0
CR_TMP_VAR   equ 88          ; owned temp varnames tuple if extracted from src
CR_TMP_CELL  equ 96          ; owned temp cellvars tuple if extracted from src
CR_TMP_FREE  equ 104         ; owned temp freevars tuple if extracted from src
CR_NEW_KINDS equ 112         ; out param for code_build_localsplus
CR_TMP       equ 120         ; scratch across a call: table cursor, a result
CR_SPEC      equ 120 + CodeSpec_size
CR_FRAME     equ ((CR_SPEC + 15) / 16) * 16 + 8    ; + 3 pushes = 16-aligned
DEF_FUNC code_method_replace, CR_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - CR_ARGS], rdi
    mov [rbp - CR_NARGS], rsi
    mov qword [rbp - CR_KW], 0
    mov qword [rbp - CR_NKW], 0
    mov qword [rbp - CR_VARNAMES], 0
    mov qword [rbp - CR_CELLVARS], 0
    mov qword [rbp - CR_FREEVARS], 0
    mov qword [rbp - CR_TMP_VAR], 0
    mov qword [rbp - CR_TMP_CELL], 0
    mov qword [rbp - CR_TMP_FREE], 0

    ; The keywords, and how many of the arguments are actually positional.
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .cr_no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - CR_KW], rax
    mov rcx, [rax + PyTupleObject.ob_size]
    mov [rbp - CR_NKW], rcx
    sub [rbp - CR_NARGS], rcx
.cr_no_kw:
    cmp qword [rbp - CR_NARGS], 1
    jne .cr_positional

    mov rax, [rbp - CR_ARGS]
    mov rax, [rax]
    mov [rbp - CR_SRC], rax
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel code_type]
    cmp rcx, rdx
    jne .cr_positional

    ; --- the spec, filled from the source; code_new steals what is in it ---
    lea rdi, [rbp - CR_SPEC]
    xor esi, esi
    mov edx, CodeSpec_size
    call ap_memset
    mov rbx, [rbp - CR_SRC]
    lea r12, [rbp - CR_SPEC]

    lea rax, [rbx + PyCodeObject.co_code]
    mov [r12 + CodeSpec.code_bytes], rax
    movsxd rax, dword [rbx + PyCodeObject.co_code_len]
    mov [r12 + CodeSpec.code_len], rax
    mov eax, [rbx + PyCodeObject.co_argcount]
    mov [r12 + CodeSpec.argcount], eax
    mov eax, [rbx + PyCodeObject.co_posonlyargcount]
    mov [r12 + CodeSpec.posonlyargcount], eax
    mov eax, [rbx + PyCodeObject.co_kwonlyargcount]
    mov [r12 + CodeSpec.kwonlyargcount], eax
    mov eax, [rbx + PyCodeObject.co_nlocals]
    mov [r12 + CodeSpec.nlocals], eax
    mov eax, [rbx + PyCodeObject.co_stacksize]
    mov [r12 + CodeSpec.stacksize], eax
    mov eax, [rbx + PyCodeObject.co_flags]
    mov [r12 + CodeSpec.flags], eax
    mov eax, [rbx + PyCodeObject.co_firstlineno]
    mov [r12 + CodeSpec.firstlineno], eax

    ; consts through exceptiontable sit in the same order in both structs,
    ; 24 bytes apart; linetable does not -- PyCodeObject keeps it past two
    ; 32-bit fields -- so it is copied on its own rather than by the stride.
    mov r13, CodeSpec.consts
.cr_copy_objs:
    cmp r13, CodeSpec.exceptiontable
    ja .cr_copied
    mov rdi, [rbx + (PyCodeObject.co_consts - CodeSpec.consts) + r13]
    mov [r12 + r13], rdi
    test rdi, rdi
    jz .cr_copy_next
    call obj_incref
.cr_copy_next:
    add r13, 8
    jmp .cr_copy_objs
.cr_copied:
    mov rdi, [rbx + PyCodeObject.co_linetable]
    mov [r12 + CodeSpec.linetable], rdi
    test rdi, rdi
    jz .cr_no_linetable
    call obj_incref
.cr_no_linetable:

    ; --- the keywords, one at a time ---
    mov qword [rbp - CR_I], 0
.cr_kw_loop:
    mov rax, [rbp - CR_I]
    cmp rax, [rbp - CR_NKW]
    jae .cr_validate_and_rebuild
    mov rcx, [rbp - CR_KW]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov r13, [rcx + rax*8]              ; the keyword's name
    mov rcx, [rbp - CR_NARGS]
    add rcx, rax
    mov rdx, [rbp - CR_ARGS]
    mov rbx, [rdx + rcx*8]              ; the value, as a Value
    lea r8, [rel cr_field_table]
.cr_scan:
    mov rdi, [r8]
    test rdi, rdi
    jz .cr_unknown_kw
    mov [rbp - CR_TMP], r8
    lea rsi, [r13 + PyStrObject.data]
    call ap_strcmp
    mov r8, [rbp - CR_TMP]
    test eax, eax
    jz .cr_apply
    add r8, CR_ROW
    jmp .cr_scan

.cr_apply:
    mov r9, [r8 + 8]                    ; the CodeSpec offset
    mov [rbp - CR_OFF], r9
    mov r10, [r8 + 16]                  ; the kind
    lea r12, [rbp - CR_SPEC]
    cmp r10, CRK_INT
    je .cr_set_int
    cmp r10, CRK_CODE
    je .cr_set_code
    ; every other kind is one object reference, type-checked first
    mov rdi, rbx
    V_TEST_PTR rdi, rax
    ja .cr_bad_type
    mov rax, [rdi + PyObject.ob_type]
    cmp r10, CRK_TUPLE
    jne .cr_chk_str
    lea rcx, [rel tuple_type]
    jmp .cr_chk_cmp
.cr_chk_str:
    cmp r10, CRK_STR
    jne .cr_chk_bytes
    lea rcx, [rel str_type]
    jmp .cr_chk_cmp
.cr_chk_bytes:
    lea rcx, [rel bytes_type]
.cr_chk_cmp:
    cmp rax, rcx
    jne .cr_bad_type
    call obj_incref
    lea r12, [rbp - CR_SPEC]
    mov r9, [rbp - CR_OFF]
    mov rax, [r12 + r9]
    mov [r12 + r9], rbx
    test rax, rax
    jz .cr_kw_next
    mov rdi, rax
    call obj_decref
    jmp .cr_kw_next

.cr_set_int:
    mov rdi, rbx
    call obj_as_index
    ERR_M1 .cr_fail_spec
    lea r12, [rbp - CR_SPEC]
    mov r9, [rbp - CR_OFF]
    mov [r12 + r9], eax
    jmp .cr_kw_next

.cr_set_code:
    mov rdi, rbx
    V_TEST_PTR rdi, rax
    ja .cr_bad_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    jne .cr_bad_type
    lea rax, [rdi + PyBytesObject.data]
    mov [r12 + CodeSpec.code_bytes], rax
    mov rax, [rdi + PyBytesObject.ob_size]
    mov [r12 + CodeSpec.code_len], rax

.cr_kw_next:
    inc qword [rbp - CR_I]
    jmp .cr_kw_loop

.cr_unknown_kw:
    ; Check the three localsplus name-tuple keywords
    lea rdi, [r13 + PyStrObject.data]
    CSTRING rsi, "co_varnames"
    call ap_strcmp
    test eax, eax
    jz .cr_set_varnames
    lea rdi, [r13 + PyStrObject.data]
    CSTRING rsi, "co_freevars"
    call ap_strcmp
    test eax, eax
    jz .cr_set_freevars
    lea rdi, [r13 + PyStrObject.data]
    CSTRING rsi, "co_cellvars"
    call ap_strcmp
    test eax, eax
    jz .cr_set_cellvars
    FAIL exc_TypeError_type, "replace() got an unexpected keyword argument", .cr_fail_spec

.cr_set_varnames:
    V_TEST_PTR rbx, rax
    ja .cr_bad_type
    IS_OBJ_TYPE rbx, tuple_type
    jne .cr_bad_type
    mov [rbp - CR_VARNAMES], rbx
    jmp .cr_kw_next

.cr_set_freevars:
    V_TEST_PTR rbx, rax
    ja .cr_bad_type
    IS_OBJ_TYPE rbx, tuple_type
    jne .cr_bad_type
    mov [rbp - CR_FREEVARS], rbx
    jmp .cr_kw_next

.cr_set_cellvars:
    V_TEST_PTR rbx, rax
    ja .cr_bad_type
    IS_OBJ_TYPE rbx, tuple_type
    jne .cr_bad_type
    mov [rbp - CR_CELLVARS], rbx
    jmp .cr_kw_next

.cr_validate_and_rebuild:
    lea r12, [rbp - CR_SPEC]
    mov rbx, [rbp - CR_SRC]
    ; Expected varnames length: new co_varnames if supplied, else src->co_nlocals
    mov rax, [rbp - CR_VARNAMES]
    test rax, rax
    jz .cr_src_vlen
    mov rsi, [rax + PyTupleObject.ob_size]
    jmp .cr_do_validate
.cr_src_vlen:
    movsxd rsi, dword [rbx + PyCodeObject.co_nlocals]
.cr_do_validate:
    mov rdi, r12
    call code_validate_spec
    ERR_M1 .cr_fail_spec

    ; If any of co_varnames / co_cellvars / co_freevars was passed, rebuild
    ; (localsplusnames, localspluskinds) through code_build_localsplus.
    mov rax, [rbp - CR_VARNAMES]
    or rax, [rbp - CR_CELLVARS]
    or rax, [rbp - CR_FREEVARS]
    jz .cr_build

    mov rax, [rbp - CR_VARNAMES]
    test rax, rax
    jnz .cr_have_var
    mov rdi, rbx
    mov esi, CO_FAST_LOCAL
    call code_names_of_kind
    mov [rbp - CR_TMP_VAR], rax
    mov [rbp - CR_VARNAMES], rax
.cr_have_var:
    mov rax, [rbp - CR_CELLVARS]
    test rax, rax
    jnz .cr_have_cell
    mov rdi, rbx
    mov esi, CO_FAST_CELL
    call code_names_of_kind
    mov [rbp - CR_TMP_CELL], rax
    mov [rbp - CR_CELLVARS], rax
.cr_have_cell:
    mov rax, [rbp - CR_FREEVARS]
    test rax, rax
    jnz .cr_have_free
    mov rdi, rbx
    mov esi, CO_FAST_FREE
    call code_names_of_kind
    mov [rbp - CR_TMP_FREE], rax
    mov [rbp - CR_FREEVARS], rax
.cr_have_free:
    mov rdi, [rbp - CR_VARNAMES]
    mov rsi, [rbp - CR_CELLVARS]
    mov rdx, [rbp - CR_FREEVARS]
    lea rcx, [rbp - CR_NEW_KINDS]
    call code_build_localsplus
    ERR_NULL .cr_fail_spec

    ; Swap rebuilt localsplusnames and localspluskinds into CodeSpec
    mov [rbp - CR_TMP], rax
    mov rdi, [r12 + CodeSpec.localsplusnames]
    test rdi, rdi
    jz .cr_no_old_lpn
    call obj_decref
.cr_no_old_lpn:
    mov rax, [rbp - CR_TMP]
    mov [r12 + CodeSpec.localsplusnames], rax
    mov rdi, [r12 + CodeSpec.localspluskinds]
    test rdi, rdi
    jz .cr_no_old_lpk
    call obj_decref
.cr_no_old_lpk:
    mov rax, [rbp - CR_NEW_KINDS]
    mov [r12 + CodeSpec.localspluskinds], rax

    ; Drop any temp tuples extracted from src
    mov rdi, [rbp - CR_TMP_VAR]
    test rdi, rdi
    jz .cr_dt1
    mov qword [rbp - CR_TMP_VAR], 0
    call obj_decref
.cr_dt1:
    mov rdi, [rbp - CR_TMP_CELL]
    test rdi, rdi
    jz .cr_dt2
    mov qword [rbp - CR_TMP_CELL], 0
    call obj_decref
.cr_dt2:
    mov rdi, [rbp - CR_TMP_FREE]
    test rdi, rdi
    jz .cr_build
    mov qword [rbp - CR_TMP_FREE], 0
    call obj_decref

.cr_build:
    lea rdi, [rbp - CR_SPEC]
    mov rsi, [rbp - CR_SRC]
    call code_audit_new
    ERR_M1 .cr_fail_spec
    lea rdi, [rbp - CR_SPEC]
    call code_new
    ; If co_code came from the source code object, despecialize the copy so
    ; live inline-cache opcodes and raw pointers do not leak into the clone.
    ; Otherwise sanitize user-supplied bytecode.
    mov rcx, [rbp - CR_SRC]
    lea rdx, [rcx + PyCodeObject.co_code]
    lea r12, [rbp - CR_SPEC]
    cmp [r12 + CodeSpec.code_bytes], rdx
    jne .cr_sanitize_user_code
    mov [rbp - CR_TMP], rax
    lea rdi, [rax + PyCodeObject.co_code]
    mov esi, [rax + PyCodeObject.co_code_len]
    call code_despecialize_buf
    mov rax, [rbp - CR_TMP]
    jmp .cr_ret
.cr_sanitize_user_code:
    mov [rbp - CR_TMP], rax
    mov rdi, rax
    call code_sanitize_user_code
    mov rax, [rbp - CR_TMP]
.cr_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret

.cr_bad_type:
    SET_EXC exc_TypeError_type, "replace() got the wrong type for a field"
.cr_fail_spec:
    mov rdi, [rbp - CR_TMP_VAR]
    test rdi, rdi
    jz .cr_ft1
    call obj_decref
.cr_ft1:
    mov rdi, [rbp - CR_TMP_CELL]
    test rdi, rdi
    jz .cr_ft2
    call obj_decref
.cr_ft2:
    mov rdi, [rbp - CR_TMP_FREE]
    test rdi, rdi
    jz .cr_ft3
    call obj_decref
.cr_ft3:
    ; The spec holds a reference on every field copied out of the source.
    lea rdi, [rbp - CR_SPEC]
    call code_spec_clear
    jmp .cr_fail
.cr_positional:
    SET_EXC exc_TypeError_type, "replace() takes no positional arguments"
.cr_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_method_replace

;; ============================================================================
;; code_audit_new(rdi = CodeSpec*, rsi = src PyCodeObject* or 0) -> 0 / -1
;; Emit PEP 578 code.__new__(code, filename, name, argcount, posonlyargcount,
;; kwonlyargcount, nlocals, stacksize, flags).
;; Fails: -1
;; ============================================================================
CAN_SPEC  equ 8
CAN_SRC   equ 16
CAN_ARGS  equ 88                ; 9 qwords: -88 .. -24
CAN_FRAME equ 96                ; + 2 pushes = 112, 16-aligned
DEF_FUNC_LOCAL code_audit_new, CAN_FRAME
    push rbx
    push r12
    extern audit_hook_count
    cmp qword [rel audit_hook_count], 0
    je .can_ok

    mov [rbp - CAN_SPEC], rdi
    mov [rbp - CAN_SRC], rsi
    mov rbx, rdi

    ; Build temporary bytes object for co_code (despecialize if copied from src).
    mov rdi, [rbx + CodeSpec.code_len]
    call bytes_new
    mov [rbp - CAN_ARGS], rax
    mov rdx, [rbx + CodeSpec.code_len]
    test rdx, rdx
    jz .can_code_ready
    lea rdi, [rax + PyBytesObject.data]
    mov rsi, [rbx + CodeSpec.code_bytes]
    call ap_memcpy
    mov rcx, [rbp - CAN_SRC]
    test rcx, rcx
    jz .can_code_ready
    lea rdx, [rcx + PyCodeObject.co_code]
    cmp [rbx + CodeSpec.code_bytes], rdx
    jne .can_code_ready
    mov rax, [rbp - CAN_ARGS]
    lea rdi, [rax + PyBytesObject.data]
    mov rsi, [rbx + CodeSpec.code_len]
    call code_despecialize_buf
.can_code_ready:
    mov rax, [rbx + CodeSpec.filename]
    mov [rbp - CAN_ARGS + 8], rax
    mov rax, [rbx + CodeSpec.name]
    mov [rbp - CAN_ARGS + 16], rax

    movsxd rdi, dword [rbx + CodeSpec.argcount]
    call val_from_i64
    mov [rbp - CAN_ARGS + 24], rax
    movsxd rdi, dword [rbx + CodeSpec.posonlyargcount]
    call val_from_i64
    mov [rbp - CAN_ARGS + 32], rax
    movsxd rdi, dword [rbx + CodeSpec.kwonlyargcount]
    call val_from_i64
    mov [rbp - CAN_ARGS + 40], rax
    movsxd rdi, dword [rbx + CodeSpec.nlocals]
    call val_from_i64
    mov [rbp - CAN_ARGS + 48], rax
    movsxd rdi, dword [rbx + CodeSpec.stacksize]
    call val_from_i64
    mov [rbp - CAN_ARGS + 56], rax
    movsxd rdi, dword [rbx + CodeSpec.flags]
    call val_from_i64
    mov [rbp - CAN_ARGS + 64], rax

    extern audit_emit_cstr_n
    CSTRING rdi, "code.__new__"
    lea rsi, [rbp - CAN_ARGS]
    mov edx, 9
    call audit_emit_cstr_n      ; err: returned to caller after cleanup
    mov r12, rax

    ; Decref temporary bytes and 6 boxed ints (filename/name are borrowed from spec).
    mov rdi, [rbp - CAN_ARGS]
    call obj_decref
    mov rax, [rbp - CAN_ARGS + 24]
    DECREF_V rax, rcx
    mov rax, [rbp - CAN_ARGS + 32]
    DECREF_V rax, rcx
    mov rax, [rbp - CAN_ARGS + 40]
    DECREF_V rax, rcx
    mov rax, [rbp - CAN_ARGS + 48]
    DECREF_V rax, rcx
    mov rax, [rbp - CAN_ARGS + 56]
    DECREF_V rax, rcx
    mov rax, [rbp - CAN_ARGS + 64]
    DECREF_V rax, rcx

    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.can_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_audit_new

;; ============================================================================
;; code_despecialize_buf(rdi = buf, rsi = byte_len) -> nothing
;;
;; Reverse in-place bytecode specialization (all 38 specialized opcodes across
;; CPython slots 6..166 and apython-only slots 200..213) and zero any
;; inline-cache payload words written into trailing CACHE entries.
;; ============================================================================
DEF_FUNC code_despecialize_buf
    xor rcx, rcx
    lea r8, [rel cd_base_op]
    lea r9, [rel cd_cache_bytes]
.cdb_loop:
    lea rdx, [rcx + 2]
    cmp rdx, rsi
    ja .cdb_done
    movzx eax, byte [rdi + rcx]
    cmp eax, 95                         ; STORE_ATTR backoff counter in CACHE
    je .cdb_zero8
    cmp eax, 171                        ; CALL backoff counter in CACHE
    je .cdb_zero6
    movzx r10d, byte [r8 + rax]
    test r10d, r10d
    jz .cdb_next
    mov byte [rdi + rcx], r10b
    movzx r10d, byte [r9 + rax]
    test r10d, r10d
    jz .cdb_next
    ; Zero r10 bytes starting at rdi + rcx + 2, clamped to rsi.
    lea r11, [rcx + 2]
.cdb_zloop:
    cmp r11, rsi
    jae .cdb_zdone
    mov byte [rdi + r11], 0
    inc r11
    dec r10d
    jnz .cdb_zloop
.cdb_zdone:
    mov rcx, r11
    jmp .cdb_loop
.cdb_zero8:
    mov r10d, 8
    lea r11, [rcx + 2]
    jmp .cdb_zloop
.cdb_zero6:
    mov r10d, 6
    lea r11, [rcx + 2]
    jmp .cdb_zloop
.cdb_next:
    add rcx, 2
    jmp .cdb_loop
.cdb_done:
    leave
    ret
END_FUNC code_despecialize_buf

section .rodata
; Generic Python 3.12 opcode for each specialized opcode 0..255 (0 = non-specialized).
global cd_base_op
cd_base_op:
    db   0,   0,   0,   0,   0,   0, 122, 122,   0,   0, 122,   0,   0, 122, 122,   0  ;   0.. 15
    db 122,   0, 122,   0,   0,  25,  25, 171, 171,   0,   0,   0, 171, 171,   0,   0  ;  16.. 31
    db   0,   0, 171,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ;  32.. 47
    db   0,   0,   0,   0,   0,   0,   0,   0,   0, 107, 107,   0,   0,   0,  93,   0  ;  48.. 63
    db  93,   0,   0,   0,   0,   0,   0,   0,   0, 106,   0,   0, 106, 106,   0,   0  ;  64.. 79
    db   0, 106, 106,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ;  80.. 95
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0, 116  ;  96..111
    db 116,  95,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ; 112..127
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ; 128..143
    db   0,   0,   0,   0,  95,   0,   0,   0,   0,  95,   0,   0,   0,   0,   0,   0  ; 144..159
    db  60,  92,   0,   0,   0,   0,  92,  92,   0,   0,   0,   0,   0,   0,   0,   0  ; 160..175
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ; 176..191
    db   0,   0,   0,   0,   0,   0,   0,   0, 122, 122, 122, 122, 122, 122, 122, 122  ; 192..207
    db 122, 122, 107, 107, 107, 107, 124, 125, 124, 125, 100, 122, 122,  93, 171, 107  ; 208..223
    db 107, 107, 107, 107, 107, 107, 107, 107, 107, 107, 107, 107, 107, 107,   0,   0  ; 224..239
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ; 240..255
; Trailing CACHE byte count to zero for specialized opcodes 0..255.
cd_cache_bytes:
    db   0,   0,   0,   0,   0,   0,   2,   2,   0,   0,   2,   0,   0,   2,   2,   0  ;   0.. 15
    db   2,   0,   2,   0,   0,   2,   2,   6,   6,   0,   0,   0,   6,   6,   0,   0  ;  16.. 31
    db   0,   0,   6,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ;  32.. 47
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   2,   2,   0,   0,   0,   2,   0  ;  48.. 63
    db   2,   0,   0,   0,   0,   0,   0,   0,   0,  18,   0,   0,  18,  18,   0,   0  ;  64.. 79
    db   0,  18,  18,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ;  80.. 95
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   8  ;  96..111
    db   8,   8,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ; 112..127
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ; 128..143
    db   0,   0,   0,   0,   8,   0,   0,   0,   0,   8,   0,   0,   0,   0,   0,   0  ; 144..159
    db   2,   2,   0,   0,   0,   0,   2,   2,   0,   0,   0,   0,   0,   0,   0,   0  ; 160..175
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ; 176..191
    db   0,   0,   0,   0,   0,   0,   0,   0,   2,   2,   2,   2,   2,   2,   2,   2  ; 192..207
    db   2,   2,   2,   2,   2,   2,   0,   0,   0,   0,   0,   2,   2,   2,   6,   2  ; 208..223
    db   2,   2,   2,   2,   2,   2,   2,   2,   2,   2,   2,   2,   2,   2,   0,   0  ; 224..239
    db   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0  ; 240..255
section .text

;; ============================================================================
;; code.co_lines() -> an iterator of (start, end, lineno)
DEF_FUNC_LOCAL code_method_co_lines
    call code_lines_list
    ERR_NULL .out
    mov rdi, rax
    call code_list_iterator
.out:
    leave
    ret
END_FUNC code_method_co_lines

;; ============================================================================
;; code_lines_list(args, nargs) -> an owned list of (start, end, lineno)
;;
;; One entry per RUN of code units on the same line: CPython's own
;; co_lines() coalesces, and `dis`, `trace` and `inspect` all read it that
;; way.  A line of None marks a run the table does not cover, which is what
;; CPython reports for a NO_LOCATION entry.
;;
;; Built from code_addr2line rather than from the line table directly: the
;; walk is the same one every other reader here uses, and a second decoder
;; would be a second thing to get wrong.
;; Fails: 0
;; ============================================================================
COL_CODE  equ 8
COL_LIST  equ 16
COL_I     equ 24
COL_N     equ 32
COL_START equ 40            ; where the current run began, in code units
COL_LINE  equ 48            ; the line that run is on
COL_TUP   equ 56
COL_LOC   equ 96            ; the four out-slots, ascending from here
COL_CUR   equ 136           ; the three-word resume cursor, ascending from here
COL_FRAME equ 144           ; + 0 pushes = 144
DEF_FUNC_LOCAL code_lines_list, COL_FRAME
    cmp rsi, 1                  ; bound, so self is the only argument
    jne .col_args
    mov rdi, [rdi]
    mov [rbp - COL_CODE], rdi
    mov eax, [rdi + PyCodeObject.co_code_len]
    shr eax, 1                  ; code units, two bytes each
    mov [rbp - COL_N], rax

    mov rdi, rax
    call list_new
    test rax, rax
    jz .col_failed
    mov [rbp - COL_LIST], rax

    mov qword [rbp - COL_I], 0
    mov qword [rbp - COL_START], 0
    mov qword [rbp - COL_LINE], -2      ; neither a line nor "no location"
    ; Ascending offsets, so the walk carries a cursor; see co_positions.
    mov qword [rbp - COL_CUR], 0
    mov qword [rbp - COL_CUR + 8], 0
    mov qword [rbp - COL_CUR + 16], 0

    ; Empty co_linetable yields no line runs (matches CPython).
    mov rax, [rbp - COL_CODE]
    mov rax, [rax + PyCodeObject.co_linetable]
    test rax, rax
    jz .col_done
    cmp qword [rax + PyBytesObject.ob_size], 0
    je .col_done

.col_loop:
    mov rax, [rbp - COL_I]
    cmp rax, [rbp - COL_N]
    jge .col_flush
    ; code_addr2location, not code_addr2line: only the first can say that an
    ; entry carries NO location, and CPython's co_lines() breaks its run
    ; there and reports None for the line.
    mov qword [rbp - COL_LOC], 0
    mov rdi, [rbp - COL_CODE]
    mov rsi, rax
    lea rdx, [rbp - COL_LOC]
    lea rcx, [rbp - COL_CUR]
    call code_addr2location_at
    mov rcx, [rbp - COL_LOC]
    cmp qword [rbp - COL_I], 0
    je .col_first
    cmp rcx, [rbp - COL_LINE]
    je .col_next
    ; A different line: close the run that ended here.
    push rcx
    sub rsp, 8
    call col_emit
    add rsp, 8
    pop rcx
    mov rax, [rbp - COL_I]
    mov [rbp - COL_START], rax
.col_first:
    mov [rbp - COL_LINE], rcx
.col_next:
    inc qword [rbp - COL_I]
    jmp .col_loop

.col_flush:
    cmp qword [rbp - COL_N], 0
    je .col_done
    call col_emit
.col_done:
    mov rax, [rbp - COL_LIST]
    leave
    ret

.col_failed:
    xor eax, eax
    xor edx, edx
    leave
    ret
.col_args:
    FAIL exc_TypeError_type, "co_lines() takes no arguments", .col_failed

;; One (start, end, line) triple, from COL_START to COL_I.  A local, because
;; it reads the caller's frame.  It sits after every dotted label that names
;; it: a non-dotted label ends their scope.
col_emit:
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .ce_done
    mov [rbp - COL_TUP], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - COL_START]
    add rcx, rcx                ; co_lines reports BYTE offsets
    V_PACK_I64 rcx, r8
    mov [rdx], rcx
    mov rcx, [rbp - COL_I]
    add rcx, rcx
    V_PACK_I64 rcx, r8
    mov [rdx + 8], rcx
    mov rcx, [rbp - COL_LINE]
    test rcx, rcx
    js .ce_none
    V_PACK_I64 rcx, r8
    jmp .ce_line
.ce_none:
    LOAD_NONE rcx
.ce_line:
    mov [rdx + 16], rcx
    mov rdi, [rbp - COL_LIST]
    mov rsi, [rbp - COL_TUP]
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - COL_TUP]
    call obj_decref
.ce_done:
    ret
END_FUNC code_lines_list

;; ============================================================================
;; code_build_lnotab(rdi = a PyCodeObject*) -> rax = a bytes object, owned
;;
;; co_lnotab: the line table as 3.9 and earlier wrote it, built from the one
;; 3.12 actually carries.  Pairs of (bytecode delta, signed line delta), a
;; pair per line CHANGE -- a delta too wide for its byte is split, with the
;; bytecode delta spent on the first piece and zero on the rest.
;;
;; Built from co_lines() rather than from the line table, for the reason
;; co_lines() itself gives: one decoder.  What co_lines reports as a run with
;; no line -- a NO_LOCATION entry -- changes nothing here, which is what
;; CPython's code_getlnotab does with the same entries.
;; ============================================================================
CBL_CODE     equ 8
CBL_LIST     equ 16
CBL_BUF      equ 24
CBL_LEN      equ 32
CBL_CAP      equ 40
CBL_I        equ 48
CBL_N        equ 56
CBL_PREVADDR equ 64
CBL_LINE     equ 72
CBL_BD       equ 80
CBL_LD       equ 88
CBL_ARGS     equ 96         ; the one Value handed to co_lines()
CBL_FRAME    equ 104        ; + 1 push = 112, 16-aligned
DEF_FUNC_LOCAL code_build_lnotab, CBL_FRAME
    push rbx
    mov [rbp - CBL_CODE], rdi
    mov [rbp - CBL_ARGS], rdi
    lea rdi, [rbp - CBL_ARGS]
    mov esi, 1
    call code_lines_list
    ERR_NULL .cbl_fail
    mov [rbp - CBL_LIST], rax

    mov edi, 64
    call ap_malloc
    test rax, rax
    jz .cbl_free_list
    mov [rbp - CBL_BUF], rax
    mov qword [rbp - CBL_CAP], 64
    mov qword [rbp - CBL_LEN], 0
    mov qword [rbp - CBL_PREVADDR], 0
    mov rax, [rbp - CBL_CODE]
    movsxd rax, dword [rax + PyCodeObject.co_firstlineno]
    mov [rbp - CBL_LINE], rax
    mov qword [rbp - CBL_I], 0
    mov rax, [rbp - CBL_LIST]
    mov rax, [rax + PyListObject.ob_size]
    mov [rbp - CBL_N], rax

.cbl_loop:
    mov rax, [rbp - CBL_I]
    cmp rax, [rbp - CBL_N]
    jge .cbl_done
    mov rcx, [rbp - CBL_LIST]
    mov rcx, [rcx + PyListObject.ob_item]
    mov rbx, [rcx + rax*8]              ; the (start, end, line) tuple
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov rdx, [rcx + 16]                 ; the line
    LOAD_NONE rax
    cmp rdx, rax
    je .cbl_next
    V_TO_I64 rdx
    cmp rdx, [rbp - CBL_LINE]
    je .cbl_next

    mov [rbp - CBL_LD], rdx             ; the new line, for a moment
    mov rax, [rcx]                      ; the run's first byte offset
    V_TO_I64 rax
    mov rsi, rax
    sub rsi, [rbp - CBL_PREVADDR]
    mov [rbp - CBL_BD], rsi
    mov [rbp - CBL_PREVADDR], rax
    mov rdx, [rbp - CBL_LD]
    mov rsi, rdx
    sub rsi, [rbp - CBL_LINE]
    mov [rbp - CBL_LD], rsi
    mov [rbp - CBL_LINE], rdx

.cbl_bchunk:
    cmp qword [rbp - CBL_BD], 255
    jle .cbl_lchunk
    mov edi, 255
    xor esi, esi
    call cbl_pair
    sub qword [rbp - CBL_BD], 255
    jmp .cbl_bchunk
.cbl_lchunk:
    cmp qword [rbp - CBL_LD], 127
    jle .cbl_lneg
    mov rdi, [rbp - CBL_BD]
    mov esi, 127
    call cbl_pair
    mov qword [rbp - CBL_BD], 0
    sub qword [rbp - CBL_LD], 127
    jmp .cbl_lchunk
.cbl_lneg:
    cmp qword [rbp - CBL_LD], -128
    jge .cbl_emit
    mov rdi, [rbp - CBL_BD]
    mov esi, 128                        ; -128, as the byte it is written as
    call cbl_pair
    mov qword [rbp - CBL_BD], 0
    add qword [rbp - CBL_LD], 128
    jmp .cbl_lneg
.cbl_emit:
    mov rdi, [rbp - CBL_BD]
    mov rsi, [rbp - CBL_LD]
    call cbl_pair
.cbl_next:
    inc qword [rbp - CBL_I]
    jmp .cbl_loop

.cbl_done:
    mov rdi, [rbp - CBL_BUF]
    mov rsi, [rbp - CBL_LEN]
    call bytes_from_data
    mov rbx, rax
    mov rdi, [rbp - CBL_BUF]
    call ap_free
    mov rdi, [rbp - CBL_LIST]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret

.cbl_free_list:
    mov rdi, [rbp - CBL_LIST]
    call obj_decref
.cbl_fail:
    xor eax, eax
    pop rbx
    leave
    ret

;; One (bytecode delta, line delta) pair.  A local, because it reads and
;; writes the caller's frame; it sits after every dotted label that names it.
cbl_pair:
    mov rax, [rbp - CBL_LEN]
    add rax, 2
    cmp rax, [rbp - CBL_CAP]
    jbe .cp_room
    push rdi
    push rsi
    sub rsp, 8                          ; three slots, so the call is aligned
    mov rdi, [rbp - CBL_BUF]
    mov rsi, [rbp - CBL_CAP]
    add rsi, rsi
    extern ap_realloc
    call ap_realloc
    add rsp, 8
    pop rsi
    pop rdi
    test rax, rax
    jz .cp_done                         ; out of memory: the pair is dropped
    mov [rbp - CBL_BUF], rax
    mov rcx, [rbp - CBL_CAP]
    add rcx, rcx
    mov [rbp - CBL_CAP], rcx
.cp_room:
    mov rax, [rbp - CBL_BUF]
    mov rcx, [rbp - CBL_LEN]
    mov [rax + rcx], dil
    mov [rax + rcx + 1], sil
    add qword [rbp - CBL_LEN], 2
.cp_done:
    ret
END_FUNC code_build_lnotab

;; ============================================================================
;; _get_co_lines_builtin() -> rax = the co_lines builtin, borrowed
;;
;; Made once and cached, the way the co_positions one is.
;; ============================================================================
DEF_FUNC_LOCAL _get_co_lines_builtin
    mov rax, [rel _co_lines_cache]
    test rax, rax
    jnz .gcl_ret
    lea rdi, [rel code_method_co_lines]
    lea rsi, [rel co_attr_lines]
    extern builtin_func_new
    call builtin_func_new
    mov [rel _co_lines_cache], rax
.gcl_ret:
    leave
    ret
END_FUNC _get_co_lines_builtin

;; ============================================================================
;; code_method_varname_from_oparg(args, nargs) -> rax = a Value
;;   -- code._varname_from_oparg(i)
;;
;; The name an oparg of the LOAD_FAST family stands for.  CPython's
;; co_localsplusnames is one tuple over the locals, the cells and the free
;; variables in that order, and the oparg indexes it directly; dis and
;; test_dis both read this rather than reassembling the three tuples.
;;
;; Out of range is an IndexError, which is what PyTuple_GetItem raises there.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL code_method_varname_from_oparg, 8   ; 1 push, so rsp is 16-aligned
    push rbx
    cmp rsi, 2
    jne .vfo_argerr
    mov rbx, [rdi]                      ; self, always a pointer
    mov rdi, [rdi + ARG1]
    call obj_as_index                   ; names the type for a non-integer
    ERR_M1 .vfo_fail
    mov rbx, [rbx + PyCodeObject.co_localsplusnames]
    test rbx, rbx
    jz .vfo_range
    test rax, rax
    js .vfo_range
    cmp rax, [rbx + PyTupleObject.ob_size]
    jge .vfo_range
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov rax, [rcx + rax*8]
    INCREF_V rax, rcx
    pop rbx
    leave
    ret
.vfo_range:
    FAIL exc_IndexError_type, "tuple index out of range", .vfo_fail
.vfo_argerr:
    SET_EXC exc_TypeError_type, "_varname_from_oparg() takes exactly 1 argument"
.vfo_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC code_method_varname_from_oparg

;; ============================================================================
;; _get_varname_builtin() -> rax = the _varname_from_oparg builtin, borrowed
;; ============================================================================
DEF_FUNC_LOCAL _get_varname_builtin
    mov rax, [rel _varname_cache]
    test rax, rax
    jnz .gvn_ret
    lea rdi, [rel code_method_varname_from_oparg]
    lea rsi, [rel co_attr_varname]
    call builtin_func_new
    mov [rel _varname_cache], rax
.gvn_ret:
    leave
    ret
END_FUNC _get_varname_builtin

;; _get_co_positions_builtin() -> rax = PyBuiltinObject* (cached)
DEF_FUNC_LOCAL _get_co_positions_builtin
    mov rax, [rel _co_positions_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel code_method_co_positions]
    lea rsi, [rel co_attr_positions]
    call builtin_func_new
    mov [rel _co_positions_cache], rax
.ret:
    leave
    ret
END_FUNC _get_co_positions_builtin

section .rodata
co_attr_positions: db "co_positions", 0
co_attr_lines: db "co_lines", 0
co_attr_varname: db "_varname_from_oparg", 0
