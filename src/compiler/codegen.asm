; codegen.asm - AST to instruction stream
;
; One emitter per node kind, reached through a jump table indexed by AST kind.
; Emitters never write a CACHE word or an EXTENDED_ARG prefix: both are
; synthesized by the assembler from the opcode metadata table, so "I forgot the
; caches on LOAD_ATTR" is not a mistake this file can make.
;
; The invariant every expression emitter keeps is that it leaves exactly one
; value on the stack.  The depth checker in assemble.asm verifies it.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_at
extern comp_error_node
extern ast_span_at
extern comp_keep
extern ast_child
extern ast_obj_at
extern buf_free
extern buf_init
extern buf_push_u32
extern buf_reserve
extern cg_store
extern cg_e_comprehension
extern cg_e_formattedvalue
extern cg_e_joinedstr
extern cg_e_await
extern cg_e_yield
extern cg_e_yieldfrom
extern cg_e_lambda
extern cg_e_call
extern cg_super_attr
extern sym_at
extern cg_nameop
extern comp_error

extern ap_memcmp
extern str_type
extern bytes_type
extern exc_SyntaxError_type

; --- Named frame-layout constants ---
CE_NPTR  equ 32
CE_SLINE equ 40          ; cg_expr only: the caller's location, saved field by
CE_SEND  equ 44          ; field across the emitter it dispatches to
CE_SCOL  equ 48
CE_SECOL equ 52
CE_ULINE equ 64          ; cg_expr's unsupported-node error: line, column
CE_UCOL  equ 72          ; and kind, across ast_span_at
CE_UKIND equ 80
CE_FRAME equ 88          ; + 3 pushes = 112, 16-aligned

section .text

;; ============================================================================
;; cg_set_qualname(rdi = Comp*, rsi = CompUnit*, edx = scope index) -> nothing
;;
;; CPython's __qualname__: every enclosing scope's name, outermost first, each
;; followed by "." if that scope is a class body and ".<locals>." otherwise,
;; and then this unit's own name.  This compiler set it to the bare name, so a
;; method compiled from source reported "m" where the same file's .pyc
;; reported "C.m", and a nested function "i" rather than "o.<locals>.i".
;; enum, dataclasses and every traceback read it.
;;
;; The chain comes from the SCOPE tree, not from a parent unit pointer: units
;; are not linked to each other, and Comp.cur_unit is not maintained across
;; the nesting.  The result is handed to the object arena, because
;; CompUnit.qualname is a borrowed reference like the rest of them.
;; ============================================================================
SQ_COMP   equ 8
SQ_UNIT   equ 16
SQ_ACC    equ 24
SQ_DEPTH  equ 32
SQ_I      equ 40
SQ_CHAIN  equ 40 + 16 * 8   ; the enclosing scope indices, innermost first
SQ_TMP    equ SQ_CHAIN + 8  ; temporaries held across a call
SQ_TMP2   equ SQ_CHAIN + 16
SQ_FRAME  equ SQ_CHAIN + 24 ; 192 + 0 pushes, 16-aligned
SQ_MAX    equ 16
global cg_set_qualname
DEF_FUNC cg_set_qualname, SQ_FRAME
    mov [rbp - SQ_COMP], rdi
    mov [rbp - SQ_UNIT], rsi
    mov qword [rbp - SQ_DEPTH], 0

    ; Walk out to the module, collecting the scopes in between.
    mov esi, edx
.sq_walk:
    test esi, esi
    jz .sq_have_chain
    mov rdi, [rbp - SQ_COMP]
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    je .sq_have_chain
    mov rdx, [rax + Scope.name]         ; this scope's own name (may be 0)
    mov esi, [rax + Scope.parent]       ; the NEXT one out
    test esi, esi
    jz .sq_have_chain
    ; If this scope's name was declared `global` in its enclosing scope, CPython
    ; resets the qualname chain to the module root (no `<locals>` prefix).
    test rdx, rdx
    jz .sq_no_glob_chk
    push rsi
    sub rsp, 8
    mov rdi, [rbp - SQ_COMP]
    extern sym_get
    call sym_get
    add rsp, 8
    pop rsi
    and eax, SCOPE_MASK
    shr eax, SCOPE_SHIFT
    cmp eax, SYM_GLOBAL_EXPLICIT
    je .sq_have_chain
.sq_no_glob_chk:
    mov rdi, [rbp - SQ_COMP]
    push rsi
    sub rsp, 8
    call sym_at
    add rsp, 8
    pop rsi
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    je .sq_have_chain
    ; PEP 695 wraps a `def f[T]` or a `class C[T]` in a hidden function scope
    ; that binds T.  It has no name and is not part of the qualname anywhere:
    ; skip it instead of dropping the chain in .sq_drop (so
    ; `class TopG[T]: class Nested[U]` produces "TopG.Nested" and generic
    ; methods keep their class).  CPython's compiler_set_qualname skips the
    ; same block.
    push rsi
    push rax
    mov esi, [rax + Scope.node]
    mov rdi, [rbp - SQ_COMP]
    call ast_at
    test rax, rax
    jz .sq_not_wrapper
    cmp byte [rax + AstNode.kind], AST_TYPEPARAMS
    jne .sq_not_wrapper
    pop rax
    pop rsi
    jmp .sq_walk                        ; skipped, and the walk goes on out
.sq_not_wrapper:
    pop rax
    pop rsi
    mov rcx, [rbp - SQ_DEPTH]
    cmp rcx, SQ_MAX
    jge .sq_have_chain                  ; deeper than any qualname anyone reads
    lea rdx, [rbp - SQ_CHAIN]
    mov [rdx + rcx*8], rsi
    inc qword [rbp - SQ_DEPTH]
    jmp .sq_walk

.sq_have_chain:
    cmp qword [rbp - SQ_DEPTH], 0
    je .sq_done                         ; directly inside the module

    ; Build outermost-first: name, separator, name, separator, ... own name.
    lea rdi, [rel cg_qn_empty]
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov [rbp - SQ_ACC], rax
    mov rcx, [rbp - SQ_DEPTH]
    mov [rbp - SQ_I], rcx

.sq_build:
    mov rcx, [rbp - SQ_I]
    test rcx, rcx
    jz .sq_own_name
    dec rcx
    mov [rbp - SQ_I], rcx
    lea rdx, [rbp - SQ_CHAIN]
    mov rsi, [rdx + rcx*8]
    mov rdi, [rbp - SQ_COMP]
    call sym_at
    mov rsi, [rax + Scope.name]
    test rsi, rsi
    jz .sq_drop                         ; unnamed: give up rather than guess
    mov rdi, [rbp - SQ_ACC]
    extern str_concat
    call str_concat           ; err: a scope's name is a str
    mov [rbp - SQ_TMP], rax
    mov rdi, [rbp - SQ_ACC]
    extern obj_decref
    call obj_decref
    mov rax, [rbp - SQ_TMP]
    mov [rbp - SQ_ACC], rax
    test rax, rax
    jz .sq_done

    ; The separator this scope contributes.
    lea rdx, [rbp - SQ_CHAIN]
    mov rcx, [rbp - SQ_I]
    mov rsi, [rdx + rcx*8]
    mov rdi, [rbp - SQ_COMP]
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    je .sq_dot
    lea rdi, [rel cg_qn_locals]
    jmp .sq_sep
.sq_dot:
    lea rdi, [rel cg_qn_dot]
.sq_sep:
    call str_from_cstr_heap
    mov [rbp - SQ_TMP], rax
    mov rdi, [rbp - SQ_ACC]
    mov rsi, rax
    call str_concat           ; err: both strs were built from C strings just above
    mov [rbp - SQ_TMP2], rax
    mov rdi, [rbp - SQ_TMP]
    call obj_decref
    mov rdi, [rbp - SQ_ACC]
    call obj_decref
    mov rax, [rbp - SQ_TMP2]
    mov [rbp - SQ_ACC], rax
    test rax, rax
    jz .sq_done
    jmp .sq_build

.sq_own_name:
    mov rdi, [rbp - SQ_ACC]
    mov rdx, [rbp - SQ_UNIT]
    mov rsi, [rdx + CompUnit.name]
    call str_concat           ; err: a scope's name is a str
    mov [rbp - SQ_TMP], rax
    mov rdi, [rbp - SQ_ACC]
    call obj_decref
    mov rax, [rbp - SQ_TMP]
    test rax, rax
    jz .sq_done
    mov [rbp - SQ_ACC], rax

    ; The arena owns it; CompUnit.qualname borrows, like every other name.
    mov rdi, [rbp - SQ_COMP]
    mov rsi, rax
    call comp_keep
    mov rax, [rbp - SQ_ACC]
    mov rdx, [rbp - SQ_UNIT]
    mov [rdx + CompUnit.qualname], rax
    leave
    ret

.sq_drop:
    mov rdi, [rbp - SQ_ACC]
    call obj_decref
.sq_done:
    leave
    ret
END_FUNC cg_set_qualname

;; ============================================================================
;; cg_unit_init(rdi = CompUnit*, rsi = filename, rdx = name) -> nothing
;; ============================================================================
CU_FILE  equ 16
CU_NAME  equ 24
CU_FRAME equ 24          ; + 1 push = 32
DEF_FUNC cg_unit_init, CU_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CU_FILE], rsi
    mov [rbp - CU_NAME], rdx

    lea rdi, [rbx + CompUnit.instrs]
    mov esi, Instr_size
    call buf_init
    lea rdi, [rbx + CompUnit.loops]
    mov esi, LoopFrame_size
    call buf_init
    lea rdi, [rbx + CompUnit.handlers]
    mov esi, Handler_size
    call buf_init
    lea rdi, [rbx + CompUnit.finallys]
    mov esi, 8
    call buf_init
    mov dword [rbx + CompUnit.cur_handler], -1
    mov dword [rbx + CompUnit.nblocks], 0
    mov qword [rbx + CompUnit.comp], 0
    lea rdi, [rbx + CompUnit.labels]
    mov esi, 4
    call buf_init
    lea rdi, [rbx + CompUnit.consts]
    mov esi, 8
    call buf_init
    lea rdi, [rbx + CompUnit.names]
    mov esi, 8
    call buf_init
    lea rdi, [rbx + CompUnit.prefix]
    mov esi, 1
    call buf_init

    mov dword [rbx + CompUnit.flags], 0
    mov dword [rbx + CompUnit.argcount], 0
    mov dword [rbx + CompUnit.posonly], 0
    mov dword [rbx + CompUnit.kwonly], 0
    mov dword [rbx + CompUnit.nlocals], 0
    mov dword [rbx + CompUnit.stacksize], 0
    mov dword [rbx + CompUnit.firstline], 1
    mov dword [rbx + CompUnit.curline], 0
    mov dword [rbx + CompUnit.curend], 0
    mov dword [rbx + CompUnit.curcol], -1
    mov dword [rbx + CompUnit.curendcol], -1
    ; And the four beside them, which nothing set.  cg_emit only writes these
    ; when it emits an instruction that HAS a line, so a unit that reaches its
    ; implicit `return None` without emitting one -- an empty module, a module
    ; that is only a comment, an empty function body -- read whatever was on
    ; the stack and put it in the line table.  "no location" is the same pair
    ; of defaults the cur* fields get.
    mov dword [rbx + CompUnit.lastline], 0
    mov dword [rbx + CompUnit.lastend], 0
    mov dword [rbx + CompUnit.lastcol], -1
    mov dword [rbx + CompUnit.lastendcol], -1
    mov rax, [rbp - CU_FILE]
    mov [rbx + CompUnit.filename], rax
    mov rax, [rbp - CU_NAME]
    mov [rbx + CompUnit.name], rax
    mov [rbx + CompUnit.qualname], rax
    mov dword [rbx + CompUnit.has_doc_slot], 0

    pop rbx
    leave
    ret
END_FUNC cg_unit_init

;; ============================================================================
;; cg_unit_free(rdi = CompUnit *u) -> nothing
;; The consts and names arrays hold borrowed references -- comp.objs owns every
;; literal -- so there is nothing to release beyond the storage itself.
;; ============================================================================
DEF_FUNC cg_unit_free, 8
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + CompUnit.prefix]
    call buf_free
    lea rdi, [rbx + CompUnit.names]
    call buf_free
    lea rdi, [rbx + CompUnit.consts]
    call buf_free
    lea rdi, [rbx + CompUnit.labels]
    call buf_free
    lea rdi, [rbx + CompUnit.finallys]
    call buf_free
    lea rdi, [rbx + CompUnit.handlers]
    call buf_free
    lea rdi, [rbx + CompUnit.loops]
    call buf_free
    lea rdi, [rbx + CompUnit.instrs]
    call buf_free
    pop rbx
    leave
    ret
END_FUNC cg_unit_free

;; ============================================================================
;; cg_emit(CompUnit *u, int opcode, uint32_t oparg, int lineno) -> Instr*
;; ============================================================================
CM_OP    equ 16
CM_ARG   equ 24
CM_LINE  equ 32
CM_FRAME equ 40          ; + 1 push = 48
DEF_FUNC cg_emit, CM_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CM_OP], rsi
    mov [rbp - CM_ARG], rdx
    mov [rbp - CM_LINE], rcx

    lea rdi, [rbx + CompUnit.instrs]
    mov esi, 1
    call buf_reserve

    mov rdx, [rbp - CM_OP]
    mov [rax + Instr.opcode], dl
    mov byte [rax + Instr.flags], 0
    ; Stamp the innermost active handler, biased by one so 0 means "none".
    mov edx, [rbx + CompUnit.cur_handler]
    inc edx
    mov [rax + Instr.handler], dx
    mov rdx, [rbp - CM_ARG]
    mov [rax + Instr.oparg], edx
    mov rdx, [rbp - CM_LINE]
    mov [rax + Instr.line], edx
    ; Where the code actually got to, for the emitters that run after
    ; cg_stmt has restored .curline to the enclosing statement's.
    test edx, edx
    jz .cm_no_line
    mov [rbx + CompUnit.lastline], edx
    ; The columns go with it, cleared here and filled in below when this
    ; instruction turns out to carry any.
    mov dword [rbx + CompUnit.lastcol], -1
    mov dword [rbx + CompUnit.lastendcol], -1
    mov [rbx + CompUnit.lastend], edx
.cm_no_line:
    mov dword [rax + Instr.offset], 0

    ; The columns come from the location the dispatcher set, and only when the
    ; caller is emitting for that same line.  An emitter that attributes an
    ; instruction to some other line -- a loop's jump back, a prologue, the
    ; sites that pass 0 for "no line" -- would otherwise pair one node's line
    ; with another node's columns, which reads as a caret under the wrong text.
    mov dword [rax + Instr.end_line], 0
    mov dword [rax + Instr.col], -1
    mov dword [rax + Instr.end_col], -1
    mov dword [rax + Instr.pad], 0
    test edx, edx
    jz .cm_done
    cmp edx, [rbx + CompUnit.curline]
    jne .cm_done
    mov ecx, [rbx + CompUnit.curcol]
    test ecx, ecx
    jl .cm_done
    mov [rax + Instr.col], ecx
    mov [rbx + CompUnit.lastcol], ecx
    mov ecx, [rbx + CompUnit.curendcol]
    mov [rax + Instr.end_col], ecx
    mov [rbx + CompUnit.lastendcol], ecx
    mov ecx, [rbx + CompUnit.curend]
    mov [rax + Instr.end_line], ecx
    mov [rbx + CompUnit.lastend], ecx
.cm_done:

    pop rbx
    leave
    ret
END_FUNC cg_emit

;; ============================================================================
;; cg_const(CompUnit *u, Value v) -> rax = index into co_consts
;;
;; Deduplicates on the raw Value word.  That is exactly conservative: identical
;; words are the same object or the same immediate, so nothing is merged that
;; must stay distinct -- notably 1 and 1.0 and True, whose encodings differ,
;; and 0.0 and -0.0, whose bit patterns do.  Two equal heap constants stay
;; separate, which costs a slot and is never wrong.
;; ============================================================================
;; ============================================================================
;; cg_const(CompUnit *u, Value v) -> rax = index into co_consts
;; Deduplicates by pointer identity and, for exact str/bytes constants, by
;; byte content so repeated string/bytes literals share one co_consts slot.
;; ============================================================================
CGC_UNIT  equ 8
CGC_VAL   equ 16
CGC_TYPE  equ 24
CGC_LEN   equ 32
CGC_DATA  equ 40
CGC_FRAME equ 40                ; + 3 pushes = 64, 16-aligned
DEF_FUNC cg_const, CGC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - CGC_UNIT], rdi
    mov [rbp - CGC_VAL], rsi
    mov qword [rbp - CGC_TYPE], 0

    ; Check if rsi is an exact str or bytes object eligible for value dedup.
    V_TEST_PTR rsi, rcx
    ja .scan_start
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    IS_TYPE rax, bytes_type
    jne .scan_start
    mov [rbp - CGC_TYPE], rax
    mov rax, [rsi + PyBytesObject.ob_size]
    mov [rbp - CGC_LEN], rax
    lea rax, [rsi + PyBytesObject.data]
    mov [rbp - CGC_DATA], rax
    jmp .scan_start
.is_str:
    mov [rbp - CGC_TYPE], rax
    mov rax, [rsi + PyStrObject.ob_size]
    mov [rbp - CGC_LEN], rax
    lea rax, [rsi + PyStrObject.data]
    mov [rbp - CGC_DATA], rax

.scan_start:
    mov r12, [rbx + CompUnit.consts + Buf.len]
    xor r13d, r13d
.scan:
    cmp r13, r12
    jae .append
    mov rdx, [rbx + CompUnit.consts + Buf.data]
    mov rdi, [rdx + r13*8]
    cmp rdi, [rbp - CGC_VAL]
    je .found
    mov rcx, [rbp - CGC_TYPE]
    test rcx, rcx
    jz .next
    V_TEST_PTR rdi, rax
    ja .next
    cmp [rdi + PyObject.ob_type], rcx
    jne .next
    IS_TYPE rcx, str_type
    jne .cmp_bytes
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, [rbp - CGC_LEN]
    jne .next
    lea rdi, [rdi + PyStrObject.data]
    jmp .do_memcmp
.cmp_bytes:
    mov rdx, [rdi + PyBytesObject.ob_size]
    cmp rdx, [rbp - CGC_LEN]
    jne .next
    lea rdi, [rdi + PyBytesObject.data]
.do_memcmp:
    mov rsi, [rbp - CGC_DATA]
    call ap_memcmp
    test eax, eax
    jz .found
.next:
    inc r13
    jmp .scan
.append:
    lea rdi, [rbx + CompUnit.consts]
    mov rsi, [rbp - CGC_VAL]
    call buf_push_ptr_local
    mov r13, [rbx + CompUnit.consts + Buf.len]
    dec r13
.found:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_const

;; ============================================================================
;; cg_name(CompUnit *u, PyStrObject *s) -> rax = index into co_names
;;
;; Names must deduplicate by text, not by identity: the same identifier is
;; interned into a fresh object at each occurrence, and without this co_names
;; would grow one entry per mention.
;; ============================================================================
CN_STR   equ 16
CN_I     equ 24
CN_FRAME equ 24          ; + 3 pushes = 48
DEF_FUNC cg_name, CN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - CN_STR], rsi
    mov r12, [rbx + CompUnit.names + Buf.len]
    xor r13d, r13d
.scan:
    cmp r13, r12
    jae .append
    mov rax, [rbx + CompUnit.names + Buf.data]
    mov rdi, [rax + r13*8]
    mov rsi, [rbp - CN_STR]
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, [rsi + PyStrObject.ob_size]
    jne .next
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [rsi + PyStrObject.data]
    mov [rbp - CN_I], r13
    call ap_memcmp
    mov r13, [rbp - CN_I]
    test eax, eax
    jz .found
.next:
    inc r13
    jmp .scan
.append:
    lea rdi, [rbx + CompUnit.names]
    mov rsi, [rbp - CN_STR]
    call buf_push_ptr_local
    mov r13, [rbx + CompUnit.names + Buf.len]
    dec r13
.found:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_name

;; ============================================================================
;; buf_push_ptr_local(rdi = Buf *b, rsi = uint64_t v) -> nothing
;; A local alias so this file does not pull in the whole arena interface just
;; for one append.
;; ============================================================================
DEF_FUNC_BARE_LOCAL buf_push_ptr_local
    extern buf_push_ptr
    jmp buf_push_ptr
END_FUNC buf_push_ptr_local

;; ============================================================================
;; cg_label_new(CompUnit *u) -> rax = label id
;; A label names the position before the next instruction emitted, which makes
;; forward references the natural case: create it, jump to it, bind it later.
;; ============================================================================
DEF_FUNC cg_label_new, 8
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + CompUnit.labels]
    mov esi, -1                          ; unbound
    call buf_push_u32
    mov rax, [rbx + CompUnit.labels + Buf.len]
    dec rax
    pop rbx
    leave
    ret
END_FUNC cg_label_new

;; ============================================================================
;; cg_label_bind(rdi = CompUnit *u, rsi = label) -> nothing
;; ============================================================================
DEF_FUNC_BARE cg_label_bind
    mov rax, [rdi + CompUnit.labels + Buf.data]
    mov rdx, [rdi + CompUnit.instrs + Buf.len]
    mov [rax + rsi*4], edx
    ret
END_FUNC cg_label_bind

;; ============================================================================
;; cg_emit_jump(rdi = CompUnit*, esi = opcode, rdx = label, ecx = lineno) -> rax = Instr*
;; Records the label id in the oparg; the assembler turns it into a delta once
;; every instruction's size is known.
;; ============================================================================
CJ_FRAME equ 24          ; + 1 push = 32
DEF_FUNC cg_emit_jump, CJ_FRAME
    push rbx
    mov rbx, rsi
    call cg_emit                        ; rdi/rsi/rdx/rcx already in place
    mov byte [rax + Instr.flags], IF_LABELARG | IF_JREL_FWD
    ; An unconditional jump ends the fallthrough edge; the depth pass needs to
    ; know that or it propagates a bogus depth into whatever follows.
    cmp rbx, OP_JUMP_FORWARD
    jne .done
    or byte [rax + Instr.flags], IF_NOFALL
.done:
    pop rbx
    leave
    ret
END_FUNC cg_emit_jump

;; ============================================================================
;; cg_emit_jump_back(rdi = CompUnit*, esi = opcode, rdx = label, ecx = lineno) -> rax = Instr*
;; A backward jump.  The delta is measured the other way round, so the flag
;; matters: with IF_JREL_FWD the assembler would compute a negative delta and
;; the fixpoint's sanity check would reject it.
;; ============================================================================
DEF_FUNC cg_emit_jump_back, CJ_FRAME
    push rbx
    mov rbx, rsi
    call cg_emit
    mov byte [rax + Instr.flags], IF_LABELARG | IF_JREL_BACK
    cmp rbx, OP_JUMP_BACKWARD
    jne .done
    or byte [rax + Instr.flags], IF_NOFALL
.done:
    pop rbx
    leave
    ret
END_FUNC cg_emit_jump_back

;; ============================================================================
;; cg_loop_push(CompUnit *u, uint64_t brk, uint64_t cont, uint64_t npop)
;; cg_loop_pop(CompUnit *u)
;; cg_loop_top(CompUnit *u) -> rax = LoopFrame*, or 0 outside any loop
;; ============================================================================
CLP_CONT  equ 8              ; continue target, across buf_reserve
CLP_NPOP  equ 16             ; pops needed to leave the loop
DEF_FUNC cg_loop_push, 16
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - CLP_CONT], rdx
    mov [rbp - CLP_NPOP], rcx
    lea rdi, [rbx + CompUnit.loops]
    mov esi, 1
    call buf_reserve
    mov [rax + LoopFrame.brk], r12d
    mov rdx, [rbp - CLP_CONT]
    mov [rax + LoopFrame.cont], edx
    mov rdx, [rbp - CLP_NPOP]
    mov [rax + LoopFrame.npop], edx
    mov edx, [rbx + CompUnit.finallys + Buf.len]
    mov [rax + LoopFrame.fdepth], edx
    inc dword [rbx + CompUnit.nblocks]
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_loop_push

;; cg_loop_pop(rdi = CompUnit *u) -> nothing
DEF_FUNC_BARE cg_loop_pop
    dec qword [rdi + CompUnit.loops + Buf.len]
    dec dword [rdi + CompUnit.nblocks]
    ret
END_FUNC cg_loop_pop

;; ============================================================================
;; cg_check_blocks(rdi = Comp *c, rsi = CompUnit *u, edx = node) -> eax = 1 ok, 0 error
;; CPython gives each code object room for CO_MAXBLOCKS nested blocks: a loop,
;; a with, a try body, a handler or a finally.  Call after opening one; the
;; error is at `node`, the statement or clause that opened it.
;; ============================================================================
CO_MAXBLOCKS equ 21
global cg_check_blocks
DEF_FUNC_BARE cg_check_blocks
    cmp dword [rsi + CompUnit.nblocks], CO_MAXBLOCKS
    ja .ccb_over
    mov eax, 1
    ret
.ccb_over:
    mov esi, edx
    CSTRING rdx, "too many statically nested blocks"
    jmp comp_error_node         ; err: its 0 is this function's own
END_FUNC cg_check_blocks

;; cg_loop_top(rdi = CompUnit *u) -> rax = LoopFrame*, or 0
DEF_FUNC_BARE cg_loop_top
    mov rax, [rdi + CompUnit.loops + Buf.len]
    test rax, rax
    jz .none
    dec rax
    shl rax, 4                          ; sizeof(LoopFrame)
    add rax, [rdi + CompUnit.loops + Buf.data]
    ret
.none:
    xor eax, eax
    ret
END_FUNC cg_loop_top

;; ============================================================================
;; cg_push_handler(rdi = CompUnit*, rsi = target, rdx = lasti) -> rax = handler index
;; cg_pop_handler(CompUnit *u)
;; Everything emitted between the two is covered by this handler.
;; ============================================================================
CPH_HANDLER equ 8            ; handler target, across buf_reserve
DEF_FUNC cg_push_handler, 16
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - CPH_HANDLER], rdx
    lea rdi, [rbx + CompUnit.handlers]
    mov esi, 1
    call buf_reserve
    mov [rax + Handler.target], r12d
    mov rdx, [rbp - CPH_HANDLER]
    mov [rax + Handler.lasti], edx
    mov dword [rax + Handler.depth], -1
    mov edx, [rbx + CompUnit.cur_handler]
    mov [rax + Handler.parent], edx
    ; Where the region opens, rather than where its stamp first appears.  A
    ; cleanup block emitted later carries the ENCLOSING handler's stamp and
    ; runs at a different depth, so scanning for the first stamped instruction
    ; would read that block's depth instead of the body's -- and if the body
    ; always raises, the first stamped instruction is unreachable dead code.
    mov edx, [rbx + CompUnit.instrs + Buf.len]
    mov [rax + Handler.open], edx
    mov dword [rax + Handler.bias], 0
    mov rax, [rbx + CompUnit.handlers + Buf.len]
    dec rax
    mov [rbx + CompUnit.cur_handler], eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_push_handler

;; cg_pop_handler(rdi = CompUnit *u) -> nothing
DEF_FUNC_BARE cg_pop_handler
    mov eax, [rdi + CompUnit.cur_handler]
    cmp eax, -1
    je .none
    mov rdx, [rdi + CompUnit.handlers + Buf.data]
    imul rax, rax, Handler_size
    mov eax, [rdx + rax + Handler.parent]
    mov [rdi + CompUnit.cur_handler], eax
.none:
    ret
END_FUNC cg_pop_handler

;; ============================================================================
;; ============================================================================
;; cg_e_namedexpr(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;;
;;     <value>; COPY 1; <store name>
;;
;; The walrus is an expression whose value is what it assigned, so the value is
;; duplicated rather than stored and reloaded -- `if (n := f()) > 5` must call
;; f once.
;; ============================================================================
CNE_LINE  equ 32
CNE_FRAME equ 40          ; + 3 pushes = 64
DEF_FUNC_LOCAL cg_e_namedexpr, CNE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CNE_LINE], rcx
    mov edx, [rax + AstNode.b]          ; the value
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - CNE_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]          ; the target name
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_namedexpr

;; ============================================================================
;; cg_cmpop(CompUnit *u, int cmpop, int lineno) -> emits one comparison
;;
;; Only the six ordering comparisons are COMPARE_OP.  `is` and `in` are
;; separate opcodes, which is why the compiler's comparison enum is wider than
;; CPython's CMP_* codes.
;;
;; COMPARE_OP's oparg is (index << 4) | mask, CPython's exact values.  The
;; generic op_compare_op reads the index; the specialized int and float
;; handlers test the mask (INT_CMP_BIT in macros.inc).
;; ============================================================================
CC_OP    equ 16
CC_LINE  equ 24
CC_FRAME equ 24          ; + 1 push = 32
DEF_FUNC cg_cmpop, CC_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CC_OP], rsi
    mov [rbp - CC_LINE], rdx

    cmp rsi, CMPOP_GE
    ja .not_compare
    lea rax, [rel cmp_oparg_table]
    movzx edx, byte [rax + rsi]
    mov rdi, rbx
    mov esi, OP_COMPARE_OP
    mov rcx, [rbp - CC_LINE]
    call cg_emit
    jmp .done

.not_compare:
    cmp rsi, CMPOP_NOTIN
    ja .identity
    ; CMPOP_IN -> CONTAINS_OP 0, CMPOP_NOTIN -> CONTAINS_OP 1
    mov rdx, rsi
    sub rdx, CMPOP_IN
    mov rdi, rbx
    mov esi, OP_CONTAINS_OP
    mov rcx, [rbp - CC_LINE]
    call cg_emit
    jmp .done

.identity:
    ; CMPOP_IS -> IS_OP 0, CMPOP_ISNOT -> IS_OP 1
    mov rdx, rsi
    sub rdx, CMPOP_IS
    mov rdi, rbx
    mov esi, OP_IS_OP
    mov rcx, [rbp - CC_LINE]
    call cg_emit
.done:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC cg_cmpop

;; ============================================================================
;; cg_set_loc(rdi = Comp*, rsi = CompUnit*, edx = node) -> nothing
;;
;; Point the unit's current location at one node.  cg_expr and cg_stmt call it
;; on the way in and put back what was there on the way out, so every
;; instruction an emitter produces without saying anything about position
;; inherits the node being compiled -- which is what gives the line table
;; columns, and the traceback its caret row.
;;
;; A node whose span was never filled in has -1 ends; the columns are dropped
;; rather than half-reported, and cg_emit then writes the line-only form.
;; ============================================================================
SLOC_NODE  equ 8
SLOC_FRAME equ 32         ; + 2 pushes = 48
DEF_FUNC cg_set_loc, SLOC_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - SLOC_NODE], rdx

    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    test rax, rax
    jz .csl_none
    mov ecx, [rax + AstNode.lineno]
    mov [r12 + CompUnit.curline], ecx
    mov ecx, [rax + AstNode.col]
    mov [r12 + CompUnit.curcol], ecx
    test ecx, ecx
    jl .csl_none

    mov rdi, rbx
    mov rsi, [rbp - SLOC_NODE]
    call ast_span_at
    test rax, rax
    jz .csl_none
    mov ecx, [rax + AstSpan.end_lineno]
    mov edx, [rax + AstSpan.end_col]
    test ecx, ecx
    jl .csl_none
    test edx, edx
    jl .csl_none
    mov [r12 + CompUnit.curend], ecx
    mov [r12 + CompUnit.curendcol], edx
    pop r12
    pop rbx
    leave
    ret
.csl_none:
    mov dword [r12 + CompUnit.curcol], -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_set_loc

;; ============================================================================
;; cg_set_attr_loc(rdi = Comp*, rsi = CompUnit*, edx = attr_node) -> nothing
;;
;; Set CompUnit.cur* to the span of the attribute identifier itself (not the
;; full `value.attr` expression), matching CPython's set_attribute_location.
;; ============================================================================
SAL_NODE  equ 8
SAL_ACOL  equ 16
SAL_ELINE equ 24
SAL_ECOL  equ 32
SAL_FRAME equ 48            ; + 2 pushes = 64, 16-aligned
global cg_set_attr_loc
DEF_FUNC cg_set_attr_loc, SAL_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - SAL_NODE], rdx

    mov rdi, rbx
    mov rsi, rdx
    call ast_span_at
    test rax, rax
    jz .sal_fallback
    mov ecx, [rax + AstSpan.end_lineno]
    mov edx, [rax + AstSpan.end_col]
    test ecx, ecx
    jl .sal_fallback
    test edx, edx
    jl .sal_fallback
    mov [rbp - SAL_ELINE], rcx
    mov [rbp - SAL_ECOL], rdx

    mov rdi, rbx
    mov rsi, [rbp - SAL_NODE]
    call ast_at
    test rax, rax
    jz .sal_fallback
    ; CPython 3.12 narrows attribute/method spans to the attribute identifier
    ; only when the attribute expression spans multiple lines; single-line
    ; `o.a` / `o.m(...)` keeps the full expression span for traceback carets.
    mov ecx, [rax + AstNode.lineno]
    cmp ecx, [rbp - SAL_ELINE]
    je .sal_fallback
    mov ecx, [rax + AstNode.c]
    test ecx, ecx
    jnz .sal_have_col
    ; Hand-built AST (no parser col): derive from end_col - attr UTF-8 length.
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rcx, [rbp - SAL_ECOL]
    test rax, rax
    jz .sal_col_ready
    mov rdx, [rax + PyStrObject.ob_size]
    sub rcx, rdx
    jns .sal_col_ready
    xor ecx, ecx
    jmp .sal_col_ready
.sal_have_col:
    dec ecx
.sal_col_ready:
    mov eax, [rbp - SAL_ELINE]
    mov [r12 + CompUnit.curline], eax
    mov [r12 + CompUnit.curend], eax
    mov [r12 + CompUnit.curcol], ecx
    mov eax, [rbp - SAL_ECOL]
    mov [r12 + CompUnit.curendcol], eax
    pop r12
    pop rbx
    leave
    ret
.sal_fallback:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SAL_NODE]
    call cg_set_loc
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_set_attr_loc

;; ============================================================================
;; cg_set_method_call_loc(rdi = Comp*, rsi = CompUnit*, edx = attr_node,
;;                        ecx = call_node) -> nothing
;;
;; Set CompUnit.cur* for a method CALL: starts at the attribute identifier and
;; ends at the closing parenthesis of the call.
;; ============================================================================
SML_CALL  equ 8
SML_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
global cg_set_method_call_loc
DEF_FUNC cg_set_method_call_loc, SML_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - SML_CALL], rcx

    call cg_set_attr_loc
    cmp dword [r12 + CompUnit.curcol], 0
    jl .sml_fallback
    mov rdi, rbx
    mov rsi, [rbp - SML_CALL]
    call ast_span_at
    test rax, rax
    jz .sml_fallback
    mov ecx, [rax + AstSpan.end_lineno]
    mov edx, [rax + AstSpan.end_col]
    test ecx, ecx
    jl .sml_fallback
    test edx, edx
    jl .sml_fallback
    mov [r12 + CompUnit.curend], ecx
    mov [r12 + CompUnit.curendcol], edx
    pop r12
    pop rbx
    leave
    ret
.sml_fallback:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SML_CALL]
    call cg_set_loc
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_set_method_call_loc

;; ============================================================================
;; cg_jump_if(rdi = Comp*, rsi = CompUnit*, edx = expr_node,
;;            rcx = target_label, r8d = jump_if_true) -> eax = 1 ok, 0 error
;;
;; Short-circuit boolean condition emitter (matching CPython's compiler_jump_if):
;; eliminates redundant COPY/POP_TOP/UNARY_NOT for `and`, `or`, `not` and
;; stamps each conditional jump with its exact operand source span.
;; ============================================================================
CJI_TGT   equ 32
CJI_TRUE  equ 40
CJI_I     equ 48
CJI_N     equ 56
CJI_FALL  equ 64
CJI_CHILD equ 72
CJI_FRAME equ 88            ; + 3 pushes = 112, 16-aligned
global cg_jump_if
DEF_FUNC cg_jump_if, CJI_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CJI_TGT], rcx
    mov [rbp - CJI_TRUE], r8

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_UNARYOP
    je .cji_unary
    cmp ecx, AST_BOOLOP
    je .cji_boolop

.cji_plain:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_expr
    test eax, eax
    jz .cji_fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov esi, OP_POP_JUMP_IF_FALSE
    cmp qword [rbp - CJI_TRUE], 0
    je .cji_emit_jmp
    mov esi, OP_POP_JUMP_IF_TRUE
.cji_emit_jmp:
    mov rdi, r12
    mov rdx, [rbp - CJI_TGT]
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit_jump
    mov eax, 1
    jmp .cji_ret

.cji_unary:
    cmp byte [rax + AstNode.subkind], UOP_NOT
    jne .cji_plain
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CJI_TGT]
    mov r8, [rbp - CJI_TRUE]
    xor r8d, 1
    call cg_jump_if
    jmp .cji_ret

.cji_boolop:
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CJI_N], rcx
    test rcx, rcx
    jz .cji_plain
    movzx eax, byte [rax + AstNode.subkind]
    ; Same sense: (BOOL_AND && !jump_if_true) or (BOOL_OR && jump_if_true)
    ; Every operand jumps straight to CJI_TGT.
    xor edx, edx
    cmp eax, BOOL_OR
    sete dl
    cmp rdx, [rbp - CJI_TRUE]
    je .cji_same

    ; Opposite sense: intermediate operands jump to a local fallthrough label
    ; with inverted sense; final operand jumps to CJI_TGT with original sense.
    mov rdi, r12
    call cg_label_new
    mov [rbp - CJI_FALL], rax
    mov qword [rbp - CJI_I], 0
.cji_opp_loop:
    mov rax, [rbp - CJI_I]
    mov rcx, [rbp - CJI_N]
    dec rcx
    cmp rax, rcx
    jae .cji_opp_last
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CJI_I]
    mov rdi, rbx
    call ast_child
    mov edx, eax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CJI_FALL]
    mov r8, [rbp - CJI_TRUE]
    xor r8d, 1
    call cg_jump_if
    test eax, eax
    jz .cji_fail
    inc qword [rbp - CJI_I]
    jmp .cji_opp_loop
.cji_opp_last:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CJI_I]
    mov rdi, rbx
    call ast_child
    mov edx, eax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CJI_TGT]
    mov r8, [rbp - CJI_TRUE]
    call cg_jump_if
    test eax, eax
    jz .cji_fail
    mov rdi, r12
    mov rsi, [rbp - CJI_FALL]
    call cg_label_bind
    mov eax, 1
    jmp .cji_ret

.cji_same:
    mov qword [rbp - CJI_I], 0
.cji_same_loop:
    mov rax, [rbp - CJI_I]
    cmp rax, [rbp - CJI_N]
    jae .cji_ok
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CJI_I]
    mov rdi, rbx
    call ast_child
    mov edx, eax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CJI_TGT]
    mov r8, [rbp - CJI_TRUE]
    call cg_jump_if
    test eax, eax
    jz .cji_fail
    inc qword [rbp - CJI_I]
    jmp .cji_same_loop

.cji_ok:
    mov eax, 1
    jmp .cji_ret
.cji_fail:
    xor eax, eax
.cji_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_jump_if

;; ============================================================================
;; cg_error(Comp *c, const char *msg) -> rax = 0
;;
;; A codegen-time SyntaxError, at the location the emitters are generating
;; for.  Passing the real line lets comp_attach_location derive the source
;; text and underline the offending keyword (e.g. "'break' outside loop").
;;
;; Comp.cur_unit is the unit cg_stmt is dispatching into, and the four
;; CompUnit.cur* fields are maintained by cg_set_loc from the node for the
;; line table; curcol == -1 means no location is available, falling back to
;; line 0.
;; ============================================================================
CGE_COMP  equ 8
CGE_MSG   equ 16
CGE_FRAME equ 24                ; + 1 push = 32, 16-aligned
global cg_error
DEF_FUNC cg_error, CGE_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CGE_MSG], rsi

    mov rax, [rdi + Comp.cur_unit]
    test rax, rax
    jz .cge_nowhere
    cmp dword [rax + CompUnit.curcol], -1
    je .cge_nowhere
    mov ecx, [rax + CompUnit.curline]
    mov r8d, [rax + CompUnit.curcol]
    mov r9d, [rax + CompUnit.curend]
    mov r10d, [rax + CompUnit.curendcol]
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    mov rdx, [rbp - CGE_MSG]
    call comp_error_span
    xor eax, eax
    pop rbx
    leave
    ret

.cge_nowhere:
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    mov rdx, [rbp - CGE_MSG]
    xor ecx, ecx
    xor r8d, r8d
    call comp_error
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cg_error

;; ============================================================================
;; cg_expr(Comp *c, CompUnit *u, uint32_t node) -> rax = 1 ok, 0 error
;;
;; Dispatches on the node kind.  Every emitter reached from here leaves exactly
;; one value on the stack; assemble.asm's depth pass is what holds them to it.
;; ============================================================================
DEF_FUNC cg_expr, CE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi                        ; Comp*
    mov r12, rsi                        ; CompUnit*
    mov r13, rdx                        ; node index

    test r13, r13
    jz .bad_node

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_COUNT
    jae .bad_node
    lea rcx, [rel cg_expr_table]
    mov rax, [rcx + rax*8]
    test rax, rax
    jz .unsupported

    mov ecx, [r12 + CompUnit.curline]
    mov [rbp - CE_SLINE], ecx
    mov ecx, [r12 + CompUnit.curend]
    mov [rbp - CE_SEND], ecx
    mov ecx, [r12 + CompUnit.curcol]
    mov [rbp - CE_SCOL], ecx
    mov ecx, [r12 + CompUnit.curendcol]
    mov [rbp - CE_SECOL], ecx
    mov [rbp - CE_NPTR], rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc

    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call qword [rbp - CE_NPTR]
    mov ecx, [rbp - CE_SLINE]
    mov [r12 + CompUnit.curline], ecx
    mov ecx, [rbp - CE_SEND]
    mov [r12 + CompUnit.curend], ecx
    mov ecx, [rbp - CE_SCOL]
    mov [r12 + CompUnit.curcol], ecx
    mov ecx, [rbp - CE_SECOL]
    mov [r12 + CompUnit.curendcol], ecx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.unsupported:
    ; A starred expression reaches here when it is in a place no emitter takes
    ; it -- `x = *a`, which CPython refuses by name.  Everything else is a
    ; node kind with no emitter at all, which is this compiler's own gap and
    ; says so.  Either way the position is the node's: it was 0 before, and a
    ; syntax error on line 0 is not a location.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov r8d, [rax + AstNode.col]
    mov [rbp - CE_ULINE], rcx
    mov [rbp - CE_UCOL], r8
    movzx eax, byte [rax + AstNode.kind]
    mov [rbp - CE_UKIND], rax
    mov rdi, rbx
    mov esi, r13d
    call ast_span_at
    mov rdx, [rbp - CE_UKIND]           ; the kind
    mov r8, [rbp - CE_UCOL]
    mov rcx, [rbp - CE_ULINE]
    mov r9d, ecx
    lea r10d, [r8d + 1]
    test rax, rax
    jz .cgu_no_span
    cmp dword [rax + AstSpan.end_lineno], -1
    je .cgu_no_span
    mov r9d, [rax + AstSpan.end_lineno]
    mov r10d, [rax + AstSpan.end_col]
.cgu_no_span:
    push rdx
    CSTRING rdx, "invalid syntax"
    pop rax
    cmp eax, AST_STARRED
    jne .cgu_have_msg
    CSTRING rdx, "can't use starred expression here"
.cgu_have_msg:
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    extern comp_error_span
    call comp_error_span
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret

.bad_node:
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call cg_error
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_expr

;; ============================================================================
;; Expression emitters.  All share the signature
;;     fn(Comp *c, CompUnit *u, uint32_t node) -> rax = 1 ok, 0 error
;; ============================================================================

;; cg_e_const(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 (LOAD_CONST)
DEF_FUNC_LOCAL cg_e_const, CE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov [rbp - CE_NPTR], rax
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at                     ; rax = the borrowed Value
    mov rdi, r12
    mov rsi, rax
    call cg_const
    mov rdx, rax
    mov rax, [rbp - CE_NPTR]
    mov ecx, [rax + AstNode.lineno]
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    call cg_emit
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_const

;; cg_e_name(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
;;
;; Which opcode that becomes is the symbol table's decision, not the syntax's.
DEF_FUNC_LOCAL cg_e_name, CE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [r12 + CompUnit.curline], ecx
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    ; `__debug__` is a compile-time constant (True when optimize == 0, False
    ; otherwise), never a runtime global lookup.
    cmp qword [rax + PyStrObject.ob_size], 9
    jne .not_debug
    push rax
    push rax                            ; 16-byte aligned
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__debug__"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    pop rax
    pop rdx
    jnz .not_debug
    extern main_sysflags
    extern bool_true
    extern bool_false
    mov rax, [gs:ThreadState.comp_optimize_override]
    test rax, rax
    jnz .dbg_opt_ov
    movzx eax, byte [rel main_sysflags + SF_OPTIMIZE]
    jmp .dbg_opt_val
.dbg_opt_ov:
    dec rax
.dbg_opt_val:
    lea rsi, [rel bool_true]
    test eax, eax
    jz .dbg_emit_const
    lea rsi, [rel bool_false]
.dbg_emit_const:
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_debug:
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_LOAD
    xor r8d, r8d
    call cg_nameop
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_name

;; cg_e_binop(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
DEF_FUNC_LOCAL cg_e_binop, CE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx edx, byte [rax + AstNode.subkind]
    mov ecx, [rax + AstNode.lineno]
    mov rdi, r12
    mov esi, OP_BINARY_OP
    call cg_emit
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_binop

;; cg_e_unaryop(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
;;
;; Unary plus emits nothing at all: CPython drops it, and there is no
;; UNARY_POSITIVE opcode in 3.12 to emit even if we wanted one.
DEF_FUNC_LOCAL cg_e_unaryop, CE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx edx, byte [rax + AstNode.subkind]
    mov ecx, [rax + AstNode.lineno]
    ; `+x` is not the identity: it calls __pos__, which a numeric class is free
    ; to define as anything.  CPython routes it through an intrinsic rather
    ; than a dedicated opcode.
    cmp edx, UOP_POS
    jne .not_pos
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, INTRINSIC_UNARY_POSITIVE
    call cg_emit
    jmp .done
.not_pos:
    mov esi, OP_UNARY_NEGATIVE
    cmp edx, UOP_NEG
    je .have_op
    mov esi, OP_UNARY_INVERT
    cmp edx, UOP_INVERT
    je .have_op
    mov esi, OP_UNARY_NOT
.have_op:
    mov rdi, r12
    xor edx, edx
    call cg_emit
.done:
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_unaryop

;; cg_e_boolop(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
;;
;;     <operand>            for each but the last
;;     COPY 1
;;     POP_JUMP_IF_FALSE end        (IF_TRUE for `or`)
;;     POP_TOP
;;     <last operand>
;;   end:
;;
;; The value that decided the result is what the expression evaluates to, which
;; is why the operand is duplicated rather than tested and discarded.
CB_ALT   equ 8           ; the else / cleanup label
CB_END   equ 32
CB_I     equ 40
CB_N     equ 48
CB_OP    equ 56
CB_LINE  equ 64
CB_FRAME equ 72          ; + 3 pushes = 96
DEF_FUNC_LOCAL cg_e_boolop, CB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CB_N], rcx
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CB_LINE], rcx
    movzx ecx, byte [rax + AstNode.subkind]
    mov esi, OP_POP_JUMP_IF_FALSE
    cmp ecx, BOOL_OR
    jne .have_op
    mov esi, OP_POP_JUMP_IF_TRUE
.have_op:
    mov [rbp - CB_OP], rsi

    mov rdi, r12
    call cg_label_new
    mov [rbp - CB_END], rax

    mov qword [rbp - CB_I], 0
.loop:
    mov rax, [rbp - CB_I]
    mov rcx, [rbp - CB_N]
    cmp rax, rcx
    jae .finish

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CB_I]
    mov rdi, rbx
    call ast_child
    push rax
    push rax                            ; 16-byte aligned
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    pop rdx
    pop rdx
    test eax, eax
    jz .fail

    mov rax, [rbp - CB_I]
    inc rax
    mov [rbp - CB_I], rax
    cmp rax, [rbp - CB_N]
    jae .finish                         ; the last operand needs no test

    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov rdi, r12
    mov rsi, [rbp - CB_OP]
    mov rdx, [rbp - CB_END]
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit_jump
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    jmp .loop

.finish:
    mov rdi, r12
    mov rsi, [rbp - CB_END]
    call cg_label_bind
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_boolop

;; cg_e_ifexp(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
DEF_FUNC_LOCAL cg_e_ifexp, CB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CB_LINE], rcx

    mov rdi, r12
    call cg_label_new
    mov [rbp - CB_I], rax               ; the `else` label
    mov rdi, r12
    call cg_label_new
    mov [rbp - CB_END], rax

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]          ; test
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    mov rdx, [rbp - CB_I]
    mov rcx, [rbp - CB_LINE]
    call cg_emit_jump

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]          ; body
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - CB_END]
    mov rcx, [rbp - CB_LINE]
    call cg_emit_jump

    mov rdi, r12
    mov rsi, [rbp - CB_I]
    call cg_label_bind

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.c]          ; orelse
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - CB_END]
    call cg_label_bind
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_ifexp

;; cg_e_compare - a chain, evaluated left to right with each operand once
;;
;;     <left> <operand 0>
;;     for each but the last comparison:
;;         SWAP 2 ; COPY 2 ; <compare> ; COPY 1
;;         POP_JUMP_IF_FALSE cleanup
;;         POP_TOP
;;         <next operand>
;;     <compare>
;;     JUMP_FORWARD end
;;   cleanup: SWAP 2 ; POP_TOP
;;   end:
;;
;; The dance keeps the operand that is about to be reused underneath the result
;; of the comparison just made, so `a < b < c` evaluates b exactly once -- which
;; is the whole reason a chain is one node rather than a fold.
section .bss
section .text

;; ============================================================================
;; ============================================================================
;; cg_check_compare(Comp *c, uint32_t node, int lineno) -> nothing
;;
;; CPython's check_compare: over each (op, operand) pair, an `is` or `is not`
;; against a literal gets one warning, naming the left operand if that is the
;; literal and the right otherwise.  It returns after the first, so a chain
;; warns once however many of its comparisons qualify.
;; ============================================================================
CCC_C     equ 8
CCC_NODE  equ 16
CCC_LINE  equ 24
CCC_LEFT  equ 32
CCC_I     equ 40
CCC_N     equ 48
CCC_OP    equ 56            ; the current operator
CCC_RIGHT equ 64            ; and its right operand
CCC_FRAME equ 64            ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL cg_check_compare, CCC_FRAME
    mov [rbp - CCC_C], rdi
    mov [rbp - CCC_NODE], rsi
    mov [rbp - CCC_LINE], rdx
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CCC_N], rcx
    mov edx, [rax + AstNode.a]
    mov [rbp - CCC_LEFT], rdx
    mov qword [rbp - CCC_I], 0
.ccc_loop:
    mov rax, [rbp - CCC_I]
    cmp rax, [rbp - CCC_N]
    jae .ccc_done
    mov rdi, [rbp - CCC_C]
    mov rsi, [rbp - CCC_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CCC_I]
    shl rdx, 1
    mov rdi, [rbp - CCC_C]
    call ast_child
    mov [rbp - CCC_OP], rax             ; the operator
    mov rdi, [rbp - CCC_C]
    mov rsi, [rbp - CCC_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CCC_I]
    shl rdx, 1
    inc rdx
    mov rdi, [rbp - CCC_C]
    call ast_child
    mov [rbp - CCC_RIGHT], rax          ; the right operand
    mov rcx, [rbp - CCC_OP]
    cmp rcx, CMPOP_IS
    je .ccc_is
    cmp rcx, CMPOP_ISNOT
    jne .ccc_next
.ccc_is:
    mov rdi, [rbp - CCC_C]
    mov rsi, rcx
    mov rdx, [rbp - CCC_LEFT]
    mov rcx, [rbp - CCC_LINE]
    call cg_warn_is_literal
    test eax, eax
    jnz .ccc_done
    mov rdi, [rbp - CCC_C]
    mov rsi, [rbp - CCC_OP]             ; the operator
    mov rdx, [rbp - CCC_RIGHT]          ; the right operand
    mov rcx, [rbp - CCC_LINE]
    call cg_warn_is_literal
    test eax, eax
    jnz .ccc_done
.ccc_next:
    mov rax, [rbp - CCC_RIGHT]
    mov [rbp - CCC_LEFT], rax
    inc qword [rbp - CCC_I]
    jmp .ccc_loop
.ccc_done:
    leave
    ret
END_FUNC cg_check_compare

;; ============================================================================
;; cg_literal_type_name(rdi = Comp *c, esi = uint32_t node)
;;   -> rax = type name C string, edx = class (1=non-callable seq, 2=non-subscr
;;      & non-callable, 3=non-callable dict, 4=callable non-subscr lambda), or
;;      rax = 0 if not a literal expression.
;; ============================================================================
DEF_FUNC_LOCAL cg_literal_type_name, 8
    push rbx
    mov rbx, rdi
    call ast_at
    test rax, rax
    jz .clt_none
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_TUPLE
    je .clt_tuple
    cmp ecx, AST_LIST
    je .clt_list
    cmp ecx, AST_LISTCOMP
    je .clt_list
    cmp ecx, AST_SET
    je .clt_set
    cmp ecx, AST_SETCOMP
    je .clt_set
    cmp ecx, AST_DICT
    je .clt_dict
    cmp ecx, AST_DICTCOMP
    je .clt_dict
    cmp ecx, AST_GENEXP
    je .clt_gen
    cmp ecx, AST_JOINEDSTR
    je .clt_str
    cmp ecx, AST_LAMBDA
    je .clt_lambda
    cmp ecx, AST_CONST
    jne .clt_none

    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .clt_none
    V_IS_INT rax, rcx
    jae .clt_int
    V_IS_FLOAT rax, rcx
    jb .clt_float
    mov rcx, [rax + PyObject.ob_type]
    extern int_type, float_type, complex_type
    extern bool_type, none_type, ellipsis_type, tuple_type
    IS_TYPE rcx, tuple_type
    je .clt_tuple
    IS_TYPE rcx, str_type
    je .clt_str
    IS_TYPE rcx, bytes_type
    je .clt_bytes
    IS_TYPE rcx, bool_type
    je .clt_bool
    IS_TYPE rcx, int_type
    je .clt_int
    IS_TYPE rcx, float_type
    je .clt_float
    IS_TYPE rcx, complex_type
    je .clt_complex
    IS_TYPE rcx, none_type
    je .clt_nonetype
    IS_TYPE rcx, ellipsis_type
    je .clt_ellipsis
    jmp .clt_none

.clt_tuple:
    CSTRING rax, "tuple"
    mov edx, 1
    jmp .clt_ret
.clt_list:
    CSTRING rax, "list"
    mov edx, 1
    jmp .clt_ret
.clt_str:
    CSTRING rax, "str"
    mov edx, 1
    jmp .clt_ret
.clt_bytes:
    CSTRING rax, "bytes"
    mov edx, 1
    jmp .clt_ret
.clt_set:
    CSTRING rax, "set"
    mov edx, 2
    jmp .clt_ret
.clt_gen:
    CSTRING rax, "generator"
    mov edx, 2
    jmp .clt_ret
.clt_int:
    CSTRING rax, "int"
    mov edx, 2
    jmp .clt_ret
.clt_float:
    CSTRING rax, "float"
    mov edx, 2
    jmp .clt_ret
.clt_complex:
    CSTRING rax, "complex"
    mov edx, 2
    jmp .clt_ret
.clt_bool:
    CSTRING rax, "bool"
    mov edx, 2
    jmp .clt_ret
.clt_nonetype:
    CSTRING rax, "NoneType"
    mov edx, 2
    jmp .clt_ret
.clt_ellipsis:
    CSTRING rax, "ellipsis"
    mov edx, 2
    jmp .clt_ret
.clt_dict:
    CSTRING rax, "dict"
    mov edx, 3
    jmp .clt_ret
.clt_lambda:
    CSTRING rax, "function"
    mov edx, 4
    jmp .clt_ret
.clt_none:
    xor eax, eax
    xor edx, edx
.clt_ret:
    pop rbx
    leave
    ret
END_FUNC cg_literal_type_name

;; ============================================================================
;; cg_emit_missed_comma(rdi = Comp *c, rsi = type name, rdx = tail, ecx = line)
;;   -> nothing
;; Formats "'<type><tail>" and records a SyntaxWarning via comp_warn.
;; ============================================================================
CEMC_COMP equ 8
CEMC_TYPE equ 16
CEMC_TAIL equ 24
CEMC_LINE equ 32
CEMC_FRAME equ 40           ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL cg_emit_missed_comma, CEMC_FRAME
    push rbx
    mov [rbp - CEMC_COMP], rdi
    mov [rbp - CEMC_TYPE], rsi
    mov [rbp - CEMC_TAIL], rdx
    mov [rbp - CEMC_LINE], rcx
    extern comp_msg_start, comp_msg_cstr
    call comp_msg_start
    mov rbx, rax
    mov rdi, rbx
    mov rax, [rbp - CEMC_TAIL]
    cmp byte [rax], "'"
    jne .cemc_no_quote
    CSTRING rsi, "'"
    call comp_msg_cstr
    mov rdi, rax
.cemc_no_quote:
    mov rsi, [rbp - CEMC_TYPE]
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - CEMC_TAIL]
    call comp_msg_cstr
    mov rdi, [rbp - CEMC_COMP]
    mov rsi, rbx
    mov edx, [rbp - CEMC_LINE]
    call comp_warn
    pop rbx
    leave
    ret
END_FUNC cg_emit_missed_comma

;; ============================================================================
;; cg_warn_bad_call(rdi = Comp *c, esi = func node, edx = lineno) -> nothing
;; Warn when calling a non-callable literal expression.
;; ============================================================================
CWB_COMP equ 8
CWB_LINE equ 16
CWB_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC cg_warn_bad_call, CWB_FRAME
    push rbx
    mov [rbp - CWB_COMP], rdi
    mov [rbp - CWB_LINE], rdx
    call cg_literal_type_name
    test rax, rax
    jz .cwbc_done
    cmp edx, 4                          ; lambda is callable
    je .cwbc_done
    mov rdi, [rbp - CWB_COMP]
    mov rsi, rax
    CSTRING rdx, "' object is not callable; perhaps you missed a comma?"
    mov ecx, [rbp - CWB_LINE]
    call cg_emit_missed_comma
.cwbc_done:
    pop rbx
    leave
    ret
END_FUNC cg_warn_bad_call

;; ============================================================================
;; cg_warn_bad_subscript(rdi = Comp *c, esi = value node, edx = index node,
;;                       ecx = lineno) -> nothing
;; Warn when subscripting a non-subscriptable literal or indexing a sequence
;; literal with a tuple.
;; ============================================================================
DEF_FUNC_LOCAL cg_warn_bad_subscript, CWB_FRAME
    push rbx
    mov [rbp - CWB_COMP], rdi
    mov [rbp - CWB_LINE], rcx
    mov rbx, rdx                        ; index node
    call cg_literal_type_name
    test rax, rax
    jz .cwbs_done
    cmp edx, 2
    je .cwbs_not_subscr
    cmp edx, 4
    je .cwbs_not_subscr
    cmp edx, 1
    jne .cwbs_done
    ; Sequence literal (list/tuple/str/bytes) indexed by a non-int/non-bool
    ; literal expression -> missed-comma SyntaxWarning.
    push rax                            ; seq type name
    sub rsp, 8
    mov rdi, [rbp - CWB_COMP]
    mov esi, ebx
    call cg_literal_type_name
    add rsp, 8
    pop rsi                             ; seq type name
    test rax, rax
    jz .cwbs_done
    cmp byte [rax], 'i'                 ; "int"
    je .cwbs_done
    cmp word [rax], 'bo'                ; "bool"
    je .cwbs_done
    push rsi                            ; seq type name
    push rax                            ; idx type name
    call comp_msg_start
    mov rbx, rax
    mov rdi, rbx
    mov rsi, [rsp + 8]
    call comp_msg_cstr
    mov rdi, rax
    CSTRING rsi, " indices must be integers or slices, not "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rsp]
    call comp_msg_cstr
    mov rdi, rax
    CSTRING rsi, "; perhaps you missed a comma?"
    call comp_msg_cstr
    add rsp, 16
    mov rdi, [rbp - CWB_COMP]
    mov rsi, rbx
    mov edx, [rbp - CWB_LINE]
    call comp_warn
    jmp .cwbs_done
.cwbs_not_subscr:
    mov rdi, [rbp - CWB_COMP]
    mov rsi, rax
    CSTRING rdx, "' object is not subscriptable; perhaps you missed a comma?"
    mov ecx, [rbp - CWB_LINE]
    call cg_emit_missed_comma
.cwbs_done:
    pop rbx
    leave
    ret
END_FUNC cg_warn_bad_subscript

;; cg_warn_is_literal(Comp *c, int op, uint32_t node, int lineno)
;;   -> eax = 1 if it warned, 0 if the operand is not a literal
;;
;; CPython's check_is_arg: `x is 1` compares identity where almost everyone
;; means equality, so it warns and names the literal's type.  None, True,
;; False and Ellipsis are the identities `is` is FOR, and say nothing.
;; ============================================================================
CWIL_C     equ 8
CWIL_OP    equ 16
CWIL_LINE  equ 24
CWIL_NODE  equ 32
CWIL_I     equ 40
CWIL_J     equ 48           ; the tuple element index, across the calls
CWIL_FRAME equ 56           ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL cg_warn_is_literal, CWIL_FRAME
    push rbx
    mov [rbp - CWIL_C], rdi
    mov [rbp - CWIL_OP], rsi
    mov [rbp - CWIL_LINE], rcx
    mov rsi, rdx
    mov [rbp - CWIL_NODE], rdx
    call ast_at
    ; A tuple display of constants is a constant in CPython -- its folder
    ; settles `()` and `(1,)` before the check runs -- and nothing folds
    ; here, so the shape is recognised instead.
    cmp byte [rax + AstNode.kind], AST_TUPLE
    je .cwil_tuple
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .cwil_no
    mov edx, [rax + AstNode.a]
    mov rdi, [rbp - CWIL_C]
    mov rsi, rdx
    call ast_obj_at
    ; The arena holds Values, so an immediate is its own type.
    V_IS_INT rax, rcx
    jae .cwil_int
    V_IS_FLOAT rax, rcx
    jbe .cwil_float
    test rax, rax
    jz .cwil_no
    mov rax, [rax + PyObject.ob_type]
    ; None, True and False are what `is` exists for.
    IS_TYPE rax, none_type
    je .cwil_no
    IS_TYPE rax, bool_type
    je .cwil_no
    lea rcx, [rel ellipsis_type]
    cmp rax, rcx
    je .cwil_no
    mov rbx, [rax + PyTypeObject.tp_name]
    jmp .cwil_have_name
.cwil_tuple:
    ; ...and only when every element is one: `(x,)` is not a constant.
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CWIL_I], rcx
    xor edx, edx
.cwil_tuple_loop:
    cmp rdx, [rbp - CWIL_I]
    jae .cwil_tuple_ok
    mov [rbp - CWIL_J], rdx
    mov rdi, [rbp - CWIL_C]
    mov rsi, [rbp - CWIL_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CWIL_J]
    mov rdi, [rbp - CWIL_C]
    call ast_child
    mov rsi, rax
    mov rdi, [rbp - CWIL_C]
    call ast_at
    mov rdx, [rbp - CWIL_J]
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .cwil_no
    inc rdx
    jmp .cwil_tuple_loop
.cwil_tuple_ok:
    CSTRING rbx, "tuple"
    jmp .cwil_have_name

.cwil_int:
    CSTRING rbx, "int"
    jmp .cwil_have_name
.cwil_float:
    CSTRING rbx, "float"
.cwil_have_name:
    TS_LEA rdi, ts_errbuf
    cmp qword [rbp - CWIL_OP], CMPOP_IS
    je .cwil_is
    CSTRING rsi, `"is not" with '`
    jmp .cwil_open
.cwil_is:
    CSTRING rsi, `"is" with '`
.cwil_open:
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, rbx
    call rbt_append_cstr
    mov rdi, rax
    cmp qword [rbp - CWIL_OP], CMPOP_IS
    je .cwil_tail_is
    CSTRING rsi, `' literal. Did you mean "!="?`
    jmp .cwil_tail
.cwil_tail_is:
    CSTRING rsi, `' literal. Did you mean "=="?`
.cwil_tail:
    call rbt_append_cstr
    mov rdi, [rbp - CWIL_C]
    TS_LEA rsi, ts_errbuf
    mov rdx, [rbp - CWIL_LINE]
    extern comp_warn
    call comp_warn
    mov eax, 1
    pop rbx
    leave
    ret
.cwil_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cg_warn_is_literal

;; cg_e_compare(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
DEF_FUNC_LOCAL cg_e_compare, CB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CB_N], rcx
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CB_LINE], rcx

    ; `x is 1` compares identity where almost everyone means equality, and
    ; CPython warns.  Done over the whole comparison before anything is
    ; emitted, so a chained one is covered by the same pass.
    mov rdi, rbx
    mov rsi, r13
    mov rdx, [rbp - CB_LINE]
    call cg_check_compare

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr                        ; the left operand
    test eax, eax
    jz .fail

    cmp qword [rbp - CB_N], 1
    jne .chained

    ; The common case: one comparison, no bookkeeping at all.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    xor edx, edx
    mov rdi, rbx
    call ast_child                      ; child 0 is the operator
    mov [rbp - CB_OP], rax
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov edx, 1
    mov rdi, rbx
    call ast_child                      ; child 1 is its operand
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov rsi, [rbp - CB_OP]
    mov rdx, [rbp - CB_LINE]
    call cg_cmpop
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret

.chained:
    mov rdi, r12
    call cg_label_new
    mov [rbp - CB_ALT], rax            ; cleanup label
    mov rdi, r12
    call cg_label_new
    mov [rbp - CB_END], rax

    ; Emit the first right-hand operand, then loop over the comparisons.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov edx, 1
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov qword [rbp - CB_I], 0
.chain_loop:
    ; operator index i lives at child 2*i, its operand at child 2*i + 1
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CB_I]
    shl rdx, 1
    mov rdi, rbx
    call ast_child
    mov [rbp - CB_OP], rax

    mov rax, [rbp - CB_I]
    inc rax
    cmp rax, [rbp - CB_N]
    jae .chain_last

    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - CB_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 2
    mov rcx, [rbp - CB_LINE]
    call cg_emit
    mov rdi, r12
    mov rsi, [rbp - CB_OP]
    mov rdx, [rbp - CB_LINE]
    call cg_cmpop
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - CB_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    mov rdx, [rbp - CB_ALT]
    mov rcx, [rbp - CB_LINE]
    call cg_emit_jump
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CB_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CB_I]
    shl rdx, 1
    add rdx, 3                          ; the next comparison's operand
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rax, [rbp - CB_I]
    inc rax
    mov [rbp - CB_I], rax
    jmp .chain_loop

.chain_last:
    mov rdi, r12
    mov rsi, [rbp - CB_OP]
    mov rdx, [rbp - CB_LINE]
    call cg_cmpop
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - CB_END]
    mov rcx, [rbp - CB_LINE]
    call cg_emit_jump

    mov rdi, r12
    mov rsi, [rbp - CB_ALT]
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - CB_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CB_LINE]
    call cg_emit
    mov rdi, r12
    mov rsi, [rbp - CB_END]
    call cg_label_bind

    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_compare

;; ============================================================================
;; cg_children(Comp *c, CompUnit *u, uint32_t node) -> rax = 1 ok, 0 error
;; Emit every child of a node in order, each leaving one value on the stack.
;; ============================================================================
CH_I     equ 32
CH_N     equ 40
CH_FRAME equ 40          ; + 3 pushes = 64
DEF_FUNC_LOCAL cg_children, CH_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CH_N], rcx
    mov qword [rbp - CH_I], 0
.loop:
    mov rax, [rbp - CH_I]
    cmp rax, [rbp - CH_N]
    jae .done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CH_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    inc qword [rbp - CH_I]
    jmp .loop
.done:
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_children

;; ============================================================================
;; cg_has_star(Comp *c, uint32_t node, int kind) -> rax = 1 if any child has it
;; ============================================================================
DEF_FUNC cg_has_star, 8
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    xor edx, edx
.loop:
    cmp rdx, rcx
    jae .no
    push rcx
    push rdx
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov rsi, rax
    mov rdx, [rsp]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    pop rdx
    pop rcx
    cmp eax, r13d
    je .yes
    inc rdx
    jmp .loop
.yes:
    mov eax, 1
    jmp .ret
.no:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_has_star

;; ============================================================================
;; cg_e_seq(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
;;
;; Without any unpacking this is just the elements followed by one BUILD_*.
;; With a `*x` among them the container is built empty and extended, because
;; BUILD_* takes a fixed count and cannot absorb an iterable of unknown length.
;; A tuple takes the list route and is converted at the end, which is what
;; CPython does and why INTRINSIC_LIST_TO_TUPLE exists.
;; ============================================================================
CS_I     equ 32
CS_N     equ 40
CS_LINE  equ 48
CS_KIND  equ 56
CS_OPEN  equ 64
CS_ADD   equ 72
CS_EXT   equ 80
; The element being emitted.  It was a bare r14 -- which is the caller's, and
; main keeps argv there across the compile, so a display anywhere in the file
; handed back a different argv and the crash landed in sys.argv construction.
CS_ELT   equ 88
CS_FRAME equ 104         ; + 3 pushes = 128
DEF_FUNC_LOCAL cg_e_seq, CS_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    mov [rbp - CS_KIND], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CS_N], rcx
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CS_LINE], rcx

    ; Pick the opcode trio for this container kind.
    mov rax, [rbp - CS_KIND]
    cmp eax, AST_LIST
    je .as_list
    cmp eax, AST_SET
    je .as_set
    ; a tuple
    mov qword [rbp - CS_OPEN], OP_BUILD_LIST
    mov qword [rbp - CS_ADD], OP_LIST_APPEND
    mov qword [rbp - CS_EXT], OP_LIST_EXTEND
    jmp .have_ops
.as_list:
    mov qword [rbp - CS_OPEN], OP_BUILD_LIST
    mov qword [rbp - CS_ADD], OP_LIST_APPEND
    mov qword [rbp - CS_EXT], OP_LIST_EXTEND
    jmp .have_ops
.as_set:
    mov qword [rbp - CS_OPEN], OP_BUILD_SET
    mov qword [rbp - CS_ADD], OP_SET_ADD
    mov qword [rbp - CS_EXT], OP_SET_UPDATE
.have_ops:

    mov rdi, rbx
    mov rsi, r13
    mov edx, AST_STARRED
    call cg_has_star
    test eax, eax
    jnz .unpacked
    ; Large literals build incrementally so co_stacksize stays O(1).
    cmp qword [rbp - CS_N], 32
    ja .unpacked

    ; The simple shape: every element, then one BUILD_*.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_children
    test eax, eax
    jz .fail
    mov rax, [rbp - CS_KIND]
    mov esi, OP_BUILD_TUPLE
    cmp eax, AST_TUPLE
    je .emit_build
    mov esi, OP_BUILD_LIST
    cmp eax, AST_LIST
    je .emit_build
    mov esi, OP_BUILD_SET
.emit_build:
    mov rdi, r12
    mov rdx, [rbp - CS_N]
    mov rcx, [rbp - CS_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

.unpacked:
    mov rdi, r12
    mov rsi, [rbp - CS_OPEN]
    xor edx, edx
    mov rcx, [rbp - CS_LINE]
    call cg_emit

    mov qword [rbp - CS_I], 0
.up_loop:
    mov rax, [rbp - CS_I]
    cmp rax, [rbp - CS_N]
    jae .up_done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CS_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - CS_ELT], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_STARRED
    je .up_star

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CS_ELT]
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov rsi, [rbp - CS_ADD]
    mov edx, 1
    mov rcx, [rbp - CS_LINE]
    call cg_emit
    jmp .up_next

.up_star:
    mov rdi, rbx
    mov rsi, [rbp - CS_ELT]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov rsi, [rbp - CS_EXT]
    mov edx, 1
    mov rcx, [rbp - CS_LINE]
    call cg_emit

.up_next:
    inc qword [rbp - CS_I]
    jmp .up_loop
.up_done:
    ; A tuple was accumulated as a list; convert it.
    cmp qword [rbp - CS_KIND], AST_TUPLE
    jne .up_ok
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, INTRINSIC_LIST_TO_TUPLE
    mov rcx, [rbp - CS_LINE]
    call cg_emit
.up_ok:
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_seq

;; ============================================================================
;; cg_e_dict(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
;; The child list is key/value pairs; a `**m` entry occupies a pair whose value
;; slot is unused, so the walk stays uniform.  Runs of literal pairs are built
;; with one BUILD_MAP and merged in, which is what keeps {**a, 1: 2} to two
;; DICT_UPDATEs rather than one per key.
;; ============================================================================
CD_I     equ 32
CD_N     equ 40
CD_LINE  equ 48
CD_RUN   equ 56
CD_ANY   equ 64
CD_ELT   equ 72          ; see CS_ELT: this was a bare r14 too
CD_FRAME equ 88          ; + 3 pushes = 112
DEF_FUNC_LOCAL cg_e_dict, CD_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    shr rcx, 1                          ; pairs
    mov [rbp - CD_N], rcx
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CD_LINE], rcx

    mov rdi, rbx
    mov rsi, r13
    mov edx, AST_DOUBLESTARRED
    call cg_has_star
    mov [rbp - CD_ANY], rax
    test rax, rax
    jnz .with_unpack
    ; Large dicts build incrementally with MAP_ADD so co_stacksize stays O(1).
    cmp qword [rbp - CD_N], 16
    ja .with_unpack

    ; No ** at all: keys and values in order, then one BUILD_MAP.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_children
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_BUILD_MAP
    mov rdx, [rbp - CD_N]
    mov rcx, [rbp - CD_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

.with_unpack:
    mov rdi, r12
    mov esi, OP_BUILD_MAP
    xor edx, edx
    mov rcx, [rbp - CD_LINE]
    call cg_emit
    mov qword [rbp - CD_I], 0

.loop:
    mov rax, [rbp - CD_I]
    cmp rax, [rbp - CD_N]
    jae .dict_done

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CD_I]
    shl rdx, 1
    mov rdi, rbx
    call ast_child
    mov [rbp - CD_ELT], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_DOUBLESTARRED
    je .unpack_entry

    ; A literal pair: emit key and value, then insert via MAP_ADD 1.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CD_ELT]
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CD_I]
    shl rdx, 1
    inc rdx
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_MAP_ADD
    mov edx, 1
    mov rcx, [rbp - CD_LINE]
    call cg_emit
    inc qword [rbp - CD_I]
    jmp .loop

.unpack_entry:
    mov rdi, rbx
    mov rsi, [rbp - CD_ELT]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_DICT_UPDATE
    mov edx, 1
    mov rcx, [rbp - CD_LINE]
    call cg_emit
    inc qword [rbp - CD_I]
    jmp .loop

.dict_done:
    mov eax, 1
    jmp .ret

.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_dict

;; ============================================================================
;; cg_e_attribute - value.name -> LOAD_ATTR (index << 1)
;; Bit 0 of the oparg is the method-call form, which pushes self alongside the
;; function; it is set by cg_e_call, not here.
;; ============================================================================
DEF_FUNC_LOCAL cg_e_attribute, CE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    ; A bare super().x goes through LOAD_SUPER_ATTR as well.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    xor ecx, ecx                        ; not a method call
    call cg_super_attr
    cmp rax, -1
    je .fail
    test rax, rax
    jnz .ret_ok
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_attr_loc
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_name
    lea rdx, [rax + rax]                ; index << 1; bit 0 stays clear
    mov ecx, [r12 + CompUnit.curline]
    mov rdi, r12
    mov esi, OP_LOAD_ATTR
    call cg_emit
.ret_ok:
    mov eax, 1
    jmp .ret
.fail:
    ; cg_super_attr answers -1 for an error it has already recorded, and this
    ; label is reached with that -1 still in rax.  Falling into the epilogue
    ; without zeroing handed it back, and every caller tests for zero -- so the
    ; recorded SyntaxError was dropped and code was emitted for an expression
    ; that was never built.
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_attribute

;; ============================================================================
;; cg_e_subscript - value[index] -> BINARY_SUBSCR
;; ============================================================================
DEF_FUNC_LOCAL cg_e_subscript, CE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    ; Emit SyntaxWarning when subscripting a non-subscriptable literal or
    ; indexing a sequence literal with a tuple (missed comma).
    push rax
    push rax                            ; 16-byte aligned
    mov edi, [rax + AstNode.lineno]
    mov ecx, [rax + AstNode.b]          ; index node
    mov esi, [rax + AstNode.a]          ; value node
    mov rdx, rcx
    mov ecx, edi                        ; lineno
    mov rdi, rbx
    call cg_warn_bad_subscript
    pop rax
    pop rax
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    ; Python 3.12: emit OP_BINARY_SLICE for 2-arg slices (obj[start:stop]),
    ; skipping PySliceObject allocation on hot str/seq slices.
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_SLICE
    jne .ces_subscr
    cmp byte [rax + AstNode.subkind], 2
    jne .ces_subscr
    pop rdx                             ; slice node index
    pop rcx
    mov rdi, rbx
    mov rsi, r12
    call cg_slice_bounds_2
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov rdi, r12
    mov esi, OP_BINARY_SLICE
    xor edx, edx
    call cg_emit
    mov eax, 1
    jmp .fail

.ces_subscr:
    pop rdx
    pop rcx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov rdi, r12
    mov esi, OP_BINARY_SUBSCR
    xor edx, edx
    call cg_emit
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_subscript

;; ============================================================================
;; cg_slice_bounds_2(rdi = Comp*, rsi = CompUnit*, edx = slice node)
;;   -> eax = 1 ok, 0 error
;; Emit start and stop bounds (None if omitted) for OP_BINARY_SLICE /
;; OP_STORE_SLICE.
;; ============================================================================
DEF_FUNC cg_slice_bounds_2, CSL_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CSL_LINE], rcx

    mov edx, [rax + AstNode.a]
    test edx, edx
    jz .csb_start_none
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .csb_fail
    jmp .csb_stop
.csb_start_none:
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rdx, rax
    mov rcx, [rbp - CSL_LINE]
    call cg_emit
.csb_stop:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    test edx, edx
    jz .csb_stop_none
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .csb_fail
    mov eax, 1
    jmp .csb_ret
.csb_stop_none:
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rdx, rax
    mov rcx, [rbp - CSL_LINE]
    call cg_emit
    mov eax, 1
    jmp .csb_ret
.csb_fail:
    xor eax, eax
.csb_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_slice_bounds_2

;; ============================================================================
;; cg_e_slice(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
;; An omitted bound is None, which is what makes x[:n] and x[None:n] the same
;; thing to the sequence protocol.
;; ============================================================================
CSL_LINE  equ 32
CSL_N     equ 40
CSL_FRAME equ 40          ; + 3 pushes = 64
DEF_FUNC_LOCAL cg_e_slice, CSL_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx ecx, byte [rax + AstNode.subkind]
    mov [rbp - CSL_N], rcx
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CSL_LINE], rcx

    mov edx, AstNode.a
    call .piece
    test eax, eax
    jz .fail
    mov edx, AstNode.b
    call .piece
    test eax, eax
    jz .fail
    cmp qword [rbp - CSL_N], 3
    jne .build
    mov edx, AstNode.c
    call .piece
    test eax, eax
    jz .fail
.build:
    mov rdi, r12
    mov esi, OP_BUILD_SLICE
    mov rdx, [rbp - CSL_N]
    mov rcx, [rbp - CSL_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

; Local: emit one bound, or None when it was omitted.  See the note in
; cg_e_dict about `call .label` and stack alignment.
.piece:
    sub rsp, 8
    push rdx
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    pop rdx
    mov edx, [rax + rdx]
    test edx, edx
    jz .piece_none
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    add rsp, 8
    ret
.piece_none:
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CSL_LINE]
    call cg_emit
    mov eax, 1
    add rsp, 8
    ret

.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_slice


section .rodata

;; COMPARE_OP oparg = (index << 4) | mask.  The mask has one bit per outcome
;; the operator calls true: 1 unordered, 2 less, 4 greater, 8 equal.
align 8
cmp_oparg_table:
    db 2        ; <
    db 26       ; <=
    db 40       ; ==
    db 55       ; !=
    db 68       ; >
    db 92       ; >=

;; AST kind -> expression emitter.  A zero entry means "not an expression, or
;; not implemented yet", and cg_expr reports it rather than emitting nothing.
align 8
cg_expr_table:
    dq 0                ;  0 AST_NULL
    dq cg_e_const       ;  1 AST_CONST
    dq cg_e_name        ;  2 AST_NAME
    dq cg_e_binop       ;  3 AST_BINOP
    dq cg_e_unaryop     ;  4 AST_UNARYOP
    dq cg_e_boolop      ;  5 AST_BOOLOP
    dq cg_e_compare     ;  6 AST_COMPARE
    dq cg_e_ifexp       ;  7 AST_IFEXP
    dq cg_e_lambda                     ;  8 AST_LAMBDA
    dq cg_e_seq         ;  9 AST_TUPLE
    dq cg_e_seq         ; 10 AST_LIST
    dq cg_e_seq         ; 11 AST_SET
    dq cg_e_dict        ; 12 AST_DICT
    dq cg_e_call        ; 13 AST_CALL
    dq cg_e_attribute   ; 14 AST_ATTRIBUTE
    dq cg_e_subscript   ; 15 AST_SUBSCRIPT
    dq cg_e_slice       ; 16 AST_SLICE
    dq 0                ; 17 AST_STARRED
    dq 0                ; 18 AST_DOUBLESTARRED
    dq 0                ; 19 AST_KEYWORD
    dq cg_e_namedexpr   ; 20 AST_NAMEDEXPR
    dq cg_e_yield                      ; 21 AST_YIELD
    dq cg_e_yieldfrom                  ; 22 AST_YIELDFROM
    dq cg_e_await       ; 23 AST_AWAIT
    dq cg_e_joinedstr                  ; 24 AST_JOINEDSTR
    dq cg_e_formattedvalue                ; 25 AST_FORMATTEDVALUE
    dq cg_e_comprehension                ; 26 AST_LISTCOMP
    dq cg_e_comprehension                ; 27 AST_SETCOMP
    dq cg_e_comprehension                ; 28 AST_DICTCOMP
    dq cg_e_comprehension                ; 29 AST_GENEXP
    dq 0                ; 30 AST_COMPREHENSION
    times (AST_COUNT - 31) dq 0

section .text

section .rodata
cg_qn_empty:  db "", 0
cg_qn_dot:    db ".", 0
cg_qn_locals: db ".<locals>.", 0
