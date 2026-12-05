;; ============================================================================
;; mro.asm -- C3 linearization, and walking it
;;
;; A heaptype records all its bases in tp_bases and their C3 linearization in
;; tp_mro.
;;
;; Attribute resolution and subtype checks step along the MRO with
;; type_mro_next: given the starting type and the current type, it returns the
;; next entry of that type's MRO.  A static type has no tp_mro and falls back
;; to tp_base.
;; ============================================================================

%include "object.inc"
%include "macros.inc"
%include "value.inc"

extern ap_malloc
extern ap_free
extern tuple_new
extern obj_dealloc
extern obj_incref
extern obj_decref
extern object_type
extern set_exception
extern exc_TypeError_type

section .text

;; ============================================================================
;; type_mro_next(rdi = origin type, rsi = current type) -> rax = next or NULL
;;
;; The origin's tp_mro is authoritative when it exists; otherwise the answer is
;; the current type's tp_base, which is what single inheritance always gave.
;; ============================================================================
DEF_FUNC_BARE type_mro_next
    test rsi, rsi
    jz .mn_none
    test rdi, rdi
    jz .mn_base
    mov r8, [rdi + PyTypeObject.tp_mro]
    test r8, r8
    jz .mn_base
    mov rcx, [r8 + PyTupleObject.ob_size]
    mov r9, [r8 + PyTupleObject.ob_item]
    xor edx, edx
.mn_scan:
    cmp rdx, rcx
    jge .mn_base                    ; current is not on this MRO after all
    cmp [r9 + rdx*8], rsi
    je .mn_found
    inc rdx
    jmp .mn_scan
.mn_found:
    inc rdx
    cmp rdx, rcx
    jge .mn_none
    mov rax, [r9 + rdx*8]
    ret
.mn_base:
    mov rax, [rsi + PyTypeObject.tp_base]
    test rax, rax
    jnz .mn_out
    ; A static type's chain ends at 0, not at object; every lookup and
    ; subclass test stopped one type short of object.
    lea rax, [rel object_type]
    cmp rsi, rax
    je .mn_none
.mn_out:
    ret
.mn_none:
    xor eax, eax
    ret
END_FUNC type_mro_next

;; ============================================================================
;; type_check_is_class(rdi = Value) -> eax 0/1
;; True when the value is a type object: its metatype is type_type,
;; user_type_metatype or exc_metatype.
;; ============================================================================
DEF_FUNC_BARE type_check_is_class
    V_TEST_PTR rdi, rax
    ja .tc_no
    test rdi, rdi
    jz .tc_no
    mov rax, [rdi + PyObject.ob_type]
    extern type_type
    lea rcx, [rel type_type]
    cmp rax, rcx
    je .tc_yes
    extern user_type_metatype
    lea rcx, [rel user_type_metatype]
    cmp rax, rcx
    je .tc_yes
    extern exc_metatype
    lea rcx, [rel exc_metatype]
    cmp rax, rcx
    je .tc_yes
    ; A user metaclass is a class too: `class C(metaclass=M)` gives C an
    ; ob_type of M, which is none of the three built-in metatypes.
    push rdi
    mov rdi, rax
    lea rsi, [rel type_type]
    call type_is_subtype
    pop rdi
    test eax, eax
    jnz .tc_yes
.tc_no:
    xor eax, eax
    ret
.tc_yes:
    mov eax, 1
    ret
END_FUNC type_check_is_class

;; ============================================================================
;; type_custom_check(rdi = class, rsi = object Value, rdx = dunder name cstr)
;;   -> rax: 1 = yes, 0 = no, -1 = no override, decide the normal way
;; Fails: -1
;;   -- the hook raised, or the truth of what it answered could not be asked.
;;   -1 with nothing pending is still "no override".
;;
;; A metaclass may define __instancecheck__ / __subclasscheck__; ABCMeta does,
;; and that is how isinstance() consults a virtual-subclass registry instead of
;; the MRO.  Only a *user* metatype is consulted -- the three builtin metatypes
;; have no such method, and looking one up on every isinstance() would cost a
;; dict probe per call.
;; ============================================================================
TCI_CLS   equ 8
TCI_OBJ   equ 16
TCI_NAME  equ 24
TCI_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC type_custom_check, TCI_FRAME
    push rbx
    mov [rbp - TCI_CLS], rdi
    mov [rbp - TCI_OBJ], rsi
    mov [rbp - TCI_NAME], rdx

    mov rdi, [rdi + PyObject.ob_type]       ; the metatype
    lea rax, [rel type_type]
    cmp rdi, rax
    je .tcc_none
    extern user_type_metatype
    lea rax, [rel user_type_metatype]
    cmp rdi, rax
    je .tcc_none
    extern exc_metatype
    lea rax, [rel exc_metatype]
    cmp rdi, rax
    je .tcc_none

    ; Look up, bind (running descriptor __get__ if any), and call hook(cls, obj).
    mov rdi, [rbp - TCI_CLS]
    mov rsi, [rbp - TCI_OBJ]
    mov rdx, [rbp - TCI_NAME]
    extern dunder_call_2
    call dunder_call_2          ; err: 0 on absent or raised -> .tcc_none (-1)
    test rax, rax
    jz .tcc_none

    push rax
    sub rsp, 8
    mov rdi, rax
    extern obj_is_true
    call obj_is_true            ; err: its -1, with the exception, is this function's too
    mov rbx, rax
    mov rdi, [rsp + 8]
    DECREF_V rdi, rdx
    add rsp, 16
    mov rax, rbx
    pop rbx
    leave
    ret

.tcc_raised:                    ; the hook raised: -1 again, but with it pending
    add rsp, 16
.tcc_none:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC type_custom_check

;; ============================================================================
;; type_is_subtype(rdi = candidate subtype, rsi = type) -> eax 0/1
;; ============================================================================
DEF_FUNC_BARE type_is_subtype
    test rdi, rdi
    jz .st_no
    mov r10, rdi                    ; origin
    mov r11, rsi                    ; target
    mov rsi, rdi                    ; walker
.st_loop:
    test rsi, rsi
    jz .st_no
    cmp rsi, r11
    je .st_yes
    mov rdi, r10
    call type_mro_next
    mov rsi, rax
    jmp .st_loop
.st_yes:
    mov eax, 1
    ret
.st_no:
    xor eax, eax
    ret
END_FUNC type_is_subtype

;; ============================================================================
;; type_mro_len(rdi = type) -> rax = number of entries in its linearization
;; ============================================================================
DEF_FUNC_BARE type_mro_len
    test rdi, rdi
    jz .ml_zero
    mov rax, [rdi + PyTypeObject.tp_mro]
    test rax, rax
    jz .ml_chain
    mov rax, [rax + PyTupleObject.ob_size]
    ret
.ml_chain:
    xor eax, eax
    lea rcx, [rel object_type]
.ml_walk:
    test rdi, rdi
    jz .ml_done
    inc rax
    cmp rdi, rcx
    je .ml_done                     ; object terminates the chain
    mov rdi, [rdi + PyTypeObject.tp_base]
    test rdi, rdi
    jnz .ml_walk
    inc rax                         ; the implicit object at the end
.ml_done:
    ret
.ml_zero:
    xor eax, eax
    ret
END_FUNC type_mro_len

;; ============================================================================
;; type_mro_fill(rdi = type, rsi = dest array) -> rax = count written
;; ============================================================================
DEF_FUNC_BARE type_mro_fill
    xor eax, eax
    test rdi, rdi
    jz .mf_done
    mov r8, [rdi + PyTypeObject.tp_mro]
    test r8, r8
    jz .mf_chain
    mov rcx, [r8 + PyTupleObject.ob_size]
    mov r9, [r8 + PyTupleObject.ob_item]
.mf_copy:
    cmp rax, rcx
    jge .mf_done
    mov rdx, [r9 + rax*8]
    mov [rsi + rax*8], rdx
    inc rax
    jmp .mf_copy
.mf_chain:
    test rdi, rdi
    jz .mf_object
    mov [rsi + rax*8], rdi
    inc rax
    mov rdi, [rdi + PyTypeObject.tp_base]
    jmp .mf_chain
.mf_object:
    ; Most static types leave tp_base at 0 rather than pointing at object, so
    ; a chain walk ends one short and object never entered the linearization:
    ; isinstance(D(), object) was False for `class D(dict)`.
    test rax, rax
    jz .mf_done
    lea rcx, [rel object_type]
    cmp [rsi + rax*8 - 8], rcx
    je .mf_done
    mov [rsi + rax*8], rcx
    inc rax
.mf_done:
    ret
END_FUNC type_mro_fill

;; ============================================================================
;; mro_compute(rdi = the new type, rsi = bases tuple or NULL)
;;   -> rax = new tuple holding the C3 linearization, one strong reference
;; Fails: 0
;;
;; L[C] = C + merge(L[B1], ..., L[Bn], [B1, ..., Bn]), taking as the next entry
;; the first sequence head that appears in no sequence's tail.
;; ============================================================================
MC_TYPE  equ 8
MC_BASES equ 16
MC_NSEQ  equ 24         ; number of sequences = nbases + 1
MC_SEQS  equ 32         ; {start, len, pos} x nseq
MC_POOL  equ 40         ; concatenated sequence contents
MC_OUT   equ 48         ; result array
MC_OUTN  equ 56
MC_TOTAL equ 64
MC_FRAME equ 88            ; + 5 pushes = 128, 16-aligned
SEQ_START equ 0
SEQ_LEN   equ 8
SEQ_POS   equ 16
SEQ_SIZE  equ 24
DEF_FUNC mro_compute, MC_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [rbp - MC_TYPE], rdi
    mov [rbp - MC_BASES], rsi
    mov qword [rbp - MC_SEQS], 0
    mov qword [rbp - MC_POOL], 0
    mov qword [rbp - MC_OUT], 0

    xor r14d, r14d                  ; nbases
    test rsi, rsi
    jz .mc_have_n
    mov r14, [rsi + PyTupleObject.ob_size]
.mc_have_n:

    ; Upper bound on the pool: every base's linearization, plus the bases
    ; sequence itself.
    mov r15, r14                    ; running total
    xor ebx, ebx
.mc_count:
    cmp rbx, r14
    jge .mc_counted
    mov rax, [rbp - MC_BASES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    ; Reject duplicate base classes before C3 merge (matches CPython TypeError).
    xor ecx, ecx
.mc_dup_chk:
    cmp rcx, rbx
    jge .mc_dup_ok
    cmp [rax + rcx*8], rdi
    je .mc_dup_base
    inc rcx
    jmp .mc_dup_chk
.mc_dup_ok:
    ; A heaptype whose tp_mro is still NULL is mid-construction (e.g. a
    ; custom mro() attempting to subclass cls before its MRO exists).
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .mc_base_ok
    cmp qword [rdi + PyTypeObject.tp_mro], 0
    je .mc_incomplete
.mc_base_ok:
    call type_mro_len
    add r15, rax
    inc rbx
    jmp .mc_count
.mc_counted:
    mov [rbp - MC_TOTAL], r15

    ; Sequence table
    lea rax, [r14 + 1]
    mov [rbp - MC_NSEQ], rax
    imul rdi, rax, SEQ_SIZE
    call ap_malloc
    mov [rbp - MC_SEQS], rax
    mov r13, rax                    ; r13 = seqs

    lea rdi, [r15 * 8]
    add rdi, 8
    call ap_malloc
    mov [rbp - MC_POOL], rax
    mov r12, rax                    ; r12 = pool cursor

    ; One sequence per base: its own linearization.
    xor ebx, ebx
.mc_fill:
    cmp rbx, r14
    jge .mc_filled
    mov rax, [rbp - MC_BASES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    mov rsi, r12
    call type_mro_fill
    imul rcx, rbx, SEQ_SIZE
    mov [r13 + rcx + SEQ_START], r12
    mov [r13 + rcx + SEQ_LEN], rax
    mov qword [r13 + rcx + SEQ_POS], 0
    lea r12, [r12 + rax*8]
    inc rbx
    jmp .mc_fill
.mc_filled:

    ; And a final sequence holding the bases in order.
    imul rcx, r14, SEQ_SIZE
    mov [r13 + rcx + SEQ_START], r12
    mov [r13 + rcx + SEQ_LEN], r14
    mov qword [r13 + rcx + SEQ_POS], 0
    xor ebx, ebx
.mc_bases:
    cmp rbx, r14
    jge .mc_based
    mov rax, [rbp - MC_BASES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax + rbx*8]
    mov [r12 + rbx*8], rax
    inc rbx
    jmp .mc_bases
.mc_based:

    ; Output: the class itself, then the merge.
    mov rdi, [rbp - MC_TOTAL]
    add rdi, 2
    shl rdi, 3
    call ap_malloc
    mov [rbp - MC_OUT], rax
    mov rcx, [rbp - MC_TYPE]
    mov [rax], rcx
    mov qword [rbp - MC_OUTN], 1

.mc_merge:
    ; Find the first head that is in no tail.
    xor r15d, r15d                  ; candidate = NULL
    xor rbx, rbx                    ; sequence index
.mc_pick:
    cmp rbx, [rbp - MC_NSEQ]
    jge .mc_picked
    imul rcx, rbx, SEQ_SIZE
    mov rdx, [r13 + rcx + SEQ_POS]
    cmp rdx, [r13 + rcx + SEQ_LEN]
    jge .mc_pick_next
    mov r12, [r13 + rcx + SEQ_START]
    mov r12, [r12 + rdx*8]          ; candidate under test

    ; Reject it if it appears in any sequence's tail.
    xor r8, r8
.mc_tail:
    cmp r8, [rbp - MC_NSEQ]
    jge .mc_accept
    imul r9, r8, SEQ_SIZE
    mov r10, [r13 + r9 + SEQ_POS]
    inc r10
    mov r11, [r13 + r9 + SEQ_LEN]
.mc_tail_scan:
    cmp r10, r11
    jge .mc_tail_next
    mov rax, [r13 + r9 + SEQ_START]
    cmp [rax + r10*8], r12
    je .mc_pick_next
    inc r10
    jmp .mc_tail_scan
.mc_tail_next:
    inc r8
    jmp .mc_tail
.mc_accept:
    mov r15, r12
    jmp .mc_picked
.mc_pick_next:
    inc rbx
    jmp .mc_pick

.mc_picked:
    test r15, r15
    jnz .mc_take

    ; Nothing selectable: either everything is consumed, or the hierarchy is
    ; inconsistent.
    xor rbx, rbx
.mc_drain_check:
    cmp rbx, [rbp - MC_NSEQ]
    jge .mc_done
    imul rcx, rbx, SEQ_SIZE
    mov rdx, [r13 + rcx + SEQ_POS]
    cmp rdx, [r13 + rcx + SEQ_LEN]
    jl .mc_inconsistent
    inc rbx
    jmp .mc_drain_check

.mc_take:
    mov rax, [rbp - MC_OUT]
    mov rcx, [rbp - MC_OUTN]
    mov [rax + rcx*8], r15
    inc rcx
    mov [rbp - MC_OUTN], rcx

    ; Advance every sequence whose head is the entry just taken.
    xor rbx, rbx
.mc_advance:
    cmp rbx, [rbp - MC_NSEQ]
    jge .mc_merge
    imul rcx, rbx, SEQ_SIZE
    mov rdx, [r13 + rcx + SEQ_POS]
    cmp rdx, [r13 + rcx + SEQ_LEN]
    jge .mc_advance_next
    mov rax, [r13 + rcx + SEQ_START]
    cmp [rax + rdx*8], r15
    jne .mc_advance_next
    inc rdx
    mov [r13 + rcx + SEQ_POS], rdx
.mc_advance_next:
    inc rbx
    jmp .mc_advance

.mc_done:
    ; Materialise the result.
    mov rdi, [rbp - MC_OUTN]
    call tuple_new
    mov r12, rax
    mov r13, [rax + PyTupleObject.ob_item]
    xor rbx, rbx
.mc_store:
    cmp rbx, [rbp - MC_OUTN]
    jge .mc_stored
    mov rax, [rbp - MC_OUT]
    mov rax, [rax + rbx*8]
    mov [r13 + rbx*8], rax
    mov rdi, rax
    call obj_incref
    inc rbx
    jmp .mc_store
.mc_stored:
    mov rdi, [rbp - MC_SEQS]
    call ap_free
    mov rdi, [rbp - MC_POOL]
    call ap_free
    mov rdi, [rbp - MC_OUT]
    call ap_free
    mov rax, r12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.mc_dup_base:
    call mro_duplicate_base_error
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.mc_incomplete:
    SET_EXC exc_TypeError_type, "Cannot extend an incomplete type"
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.mc_inconsistent:
    mov rdi, [rbp - MC_SEQS]
    mov rsi, [rbp - MC_NSEQ]
    call mro_inconsistent_error
    mov rdi, [rbp - MC_SEQS]
    call ap_free
    mov rdi, [rbp - MC_POOL]
    call ap_free
    mov rdi, [rbp - MC_OUT]
    call ap_free
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC mro_compute

;; ============================================================================
;; mro_duplicate_base_error(rdi = PyTypeObject *base) -> void
;; Sets TypeError: "duplicate base class <name>".
;; ============================================================================
MDB_BUF   equ 128
MDB_FRAME equ 136               ; + 1 push (rbx) = 144, 16-aligned
DEF_FUNC_LOCAL mro_duplicate_base_error, MDB_FRAME
    push rbx
    mov rbx, rdi
    lea rdi, [rbp - MDB_BUF]
    CSTRING rsi, "duplicate base class "
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rsi, [rbx + PyTypeObject.tp_name]
    test rsi, rsi
    jz .mdb_set
    mov rdi, rax
    call rbt_append_cstr
.mdb_set:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - MDB_BUF]
    call set_exception
    pop rbx
    leave
    ret
END_FUNC mro_duplicate_base_error

;; ============================================================================
;; mro_inconsistent_error(rdi = seqs, rsi = nseq) -> void
;; Sets TypeError listing the distinct conflicting head base names.
;; ============================================================================
MIE_SEQS  equ 8
MIE_NSEQ  equ 16
MIE_FIRST equ 24
MIE_BUF   equ 544               ; 512-byte message buffer (32..544)
MIE_FRAME equ 552               ; + 3 pushes = 576, 16-aligned
DEF_FUNC_LOCAL mro_inconsistent_error, MIE_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - MIE_SEQS], rdi
    mov [rbp - MIE_NSEQ], rsi
    mov qword [rbp - MIE_FIRST], 1

    lea rdi, [rbp - MIE_BUF]
    CSTRING rsi, `Cannot create a consistent method resolution\norder (MRO) for bases `
    extern rbt_append_cstr
    call rbt_append_cstr
    mov r12, rax                ; cursor in MIE_BUF
    ; Keep >= 83 bytes of headroom inside the 512-byte MIE_BUF so ", " (2B) +
    ; rbt_append_cstr's 80-byte cap + NUL cannot overflow past rbp - 32.
    lea r13, [rbp - MIE_BUF + 420]

    xor ebx, ebx
.mie_loop:
    cmp rbx, [rbp - MIE_NSEQ]
    jge .mie_set
    mov rax, [rbp - MIE_SEQS]
    imul rcx, rbx, SEQ_SIZE
    mov rdx, [rax + rcx + SEQ_POS]
    cmp rdx, [rax + rcx + SEQ_LEN]
    jge .mie_next
    mov rax, [rax + rcx + SEQ_START]
    mov r8, [rax + rdx*8]       ; head type
    ; Deduplicate against earlier non-empty sequence heads.
    xor r9d, r9d
.mie_dup:
    cmp r9, rbx
    jge .mie_emit
    mov rax, [rbp - MIE_SEQS]
    imul rcx, r9, SEQ_SIZE
    mov rdx, [rax + rcx + SEQ_POS]
    cmp rdx, [rax + rcx + SEQ_LEN]
    jge .mie_dup_next
    mov rax, [rax + rcx + SEQ_START]
    cmp [rax + rdx*8], r8
    je .mie_next
.mie_dup_next:
    inc r9
    jmp .mie_dup
.mie_emit:
    cmp r12, r13
    jae .mie_set
    cmp qword [rbp - MIE_FIRST], 0
    jne .mie_no_sep
    mov rdi, r12
    CSTRING rsi, ", "
    push r8
    sub rsp, 8
    call rbt_append_cstr
    add rsp, 8
    pop r8
    mov r12, rax
.mie_no_sep:
    mov qword [rbp - MIE_FIRST], 0
    mov rsi, [r8 + PyTypeObject.tp_name]
    test rsi, rsi
    jz .mie_next
    mov rdi, r12
    call rbt_append_cstr
    mov r12, rax
.mie_next:
    inc rbx
    jmp .mie_loop
.mie_set:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - MIE_BUF]
    extern set_exception
    call set_exception
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC mro_inconsistent_error

;; ============================================================================
;; mro_internal(rdi = PyTypeObject *cls, rsi = bases tuple or NULL)
;;   -> rax = new MRO tuple (owned), or 0 with exception pending
;; Fails: 0
;;
;; Dispatches to a custom metaclass's mro() when overridden, converts its
;; return value to a tuple, and validates every entry's type and solid-base
;; layout (matching CPython's mro_internal / mro_check).  Falls back directly
;; to C3 mro_compute when using the default type.mro.
;; ============================================================================
MI_CLS    equ 8
MI_BASES  equ 16
MI_FN     equ 24
MI_RES    equ 32
MI_TUP    equ 40
MI_SOLID  equ 48
MI_FRAME  equ 64                ; + 2 pushes = 80, 16-aligned
global mro_internal
DEF_FUNC mro_internal, MI_FRAME
    push rbx
    push r12
    mov [rbp - MI_CLS], rdi
    mov [rbp - MI_BASES], rsi

    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel type_type]
    cmp rax, rcx
    je .mi_default
    lea rcx, [rel user_type_metatype]
    cmp rax, rcx
    je .mi_default
    lea rcx, [rel exc_metatype]
    cmp rax, rcx
    je .mi_default

    ; Look up "mro" on the metaclass MRO.  If owned by type_type (not
    ; overridden), take the fast C3 path directly.
    mov rdi, rax
    push rdi
    sub rsp, 8
    CSTRING rdi, "mro"
    extern str_intern_cstr
    call str_intern_cstr
    mov rsi, rax
    add rsp, 8
    pop rdi
    extern type_lookup_cached
    call type_lookup_cached     ; rax = owned Value or 0, rcx = owner
    test rax, rax
    jz .mi_default
    lea rdx, [rel type_type]
    cmp rcx, rdx
    jne .mi_custom
    DECREF_V rax, rdx
.mi_default:
    mov rdi, [rbp - MI_CLS]
    mov rsi, [rbp - MI_BASES]
    call mro_compute            ; err: 0 returned directly to caller
    pop r12
    pop rbx
    leave
    ret

.mi_custom:
    mov [rbp - MI_FN], rax
    ; Invoke mro_fn(cls) with 1 arg (clearing kw_names_pending across call).
    mov rcx, [gs:ThreadState.kw_names_pending]
    push rcx
    sub rsp, 8
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, rax
    lea rsi, [rbp - MI_CLS]
    mov edx, 1
    extern obj_call_n
    call obj_call_n             ; err: checked below after restoring kw_names & releasing fn
    mov [rbp - MI_RES], rax
    add rsp, 8
    pop rcx
    mov [gs:ThreadState.kw_names_pending], rcx
    mov rdi, [rbp - MI_FN]
    DECREF_V rdi, rdx
    cmp qword [rbp - MI_RES], 0
    je .mi_fail

    ; Convert custom mro() result to a tuple.
    lea rdi, [rel tuple_type]
    lea rsi, [rbp - MI_RES]
    mov edx, 1
    extern tuple_type
    extern tuple_type_call
    call tuple_type_call        ; err: checked below after releasing MI_RES
    mov [rbp - MI_TUP], rax
    mov rdi, [rbp - MI_RES]
    DECREF_V rdi, rdx
    mov rax, [rbp - MI_TUP]
    test rax, rax
    jz .mi_fail

    ; Validate mro_tuple (CPython's mro_check):
    ; every element must be a type whose solid_base is a base of solid_base(cls).
    mov rdi, [rbp - MI_CLS]
    extern tya_solid_base
    call tya_solid_base
    mov [rbp - MI_SOLID], rax

    mov rbx, [rbp - MI_TUP]
    mov r12, [rbx + PyTupleObject.ob_size]
    xor ecx, ecx
.mi_chk_loop:
    cmp rcx, r12
    jge .mi_ok
    push rcx
    sub rsp, 8
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    V_TEST_PTR rdi, rdx
    ja .mi_non_class
    test rdi, rdi
    jz .mi_non_class
    mov rax, [rdi + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .mi_non_class
    call tya_solid_base
    mov rsi, rax
    mov rdi, [rbp - MI_SOLID]
    call type_is_subtype
    test eax, eax
    jz .mi_bad_layout
    add rsp, 8
    pop rcx
    inc rcx
    jmp .mi_chk_loop

.mi_ok:
    mov rax, [rbp - MI_TUP]
    pop r12
    pop rbx
    leave
    ret

.mi_non_class:
    add rsp, 8
    pop rcx
    mov rdi, [rbp - MI_TUP]
    call obj_decref
    SET_EXC exc_TypeError_type, "mro() returned a non-class"
    jmp .mi_fail
.mi_bad_layout:
    add rsp, 8
    pop rcx
    mov rdi, [rbp - MI_TUP]
    call obj_decref
    SET_EXC exc_TypeError_type, "mro() returned base with unsuitable layout"
.mi_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC mro_internal

;; ============================================================================
;; type_has_base_cycle(rdi = candidate base, rsi = target cls) -> eax = 0/1
;; Checks if candidate reaches target through tp_mro OR through tp_bases/tp_base
;; (catching cycles created reentrantly before tp_mro is updated).
;; ============================================================================
THBC_CLS   equ 8
THBC_DEPTH equ 16
THBC_BASES equ 24
THBC_IDX   equ 32
THBC_FRAME equ 48               ; + 2 pushes = 64, 16-aligned
global type_has_base_cycle
DEF_FUNC type_has_base_cycle, THBC_FRAME
    push rbx
    push r12
    mov edx, 128                ; depth guard
    call thbc_walk
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_has_base_cycle

;; thbc_walk(rdi = cur, rsi = target, edx = depth_left) -> eax = 0/1
DEF_FUNC_LOCAL thbc_walk, THBC_FRAME
    push rbx
    push r12
    test rdi, rdi
    jz .tw_no
    cmp rdi, rsi
    je .tw_yes
    test edx, edx
    jz .tw_no
    mov [rbp - THBC_CLS], rsi
    dec edx
    mov [rbp - THBC_DEPTH], rdx
    mov rbx, rdi

    ; Check tp_mro via type_is_subtype
    call type_is_subtype
    test eax, eax
    jnz .tw_yes

    ; Check tp_base directly
    mov rdi, [rbx + PyTypeObject.tp_base]
    mov rsi, [rbp - THBC_CLS]
    mov rdx, [rbp - THBC_DEPTH]
    call thbc_walk
    test eax, eax
    jnz .tw_yes

    ; Walk tp_bases tuple if present
    mov rax, [rbx + PyTypeObject.tp_bases]
    test rax, rax
    jz .tw_no
    mov [rbp - THBC_BASES], rax
    mov qword [rbp - THBC_IDX], 0
.tw_loop:
    mov rax, [rbp - THBC_BASES]
    mov rcx, [rbp - THBC_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .tw_no
    inc qword [rbp - THBC_IDX]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdi, [rdx + rcx*8]
    mov rsi, [rbp - THBC_CLS]
    mov rdx, [rbp - THBC_DEPTH]
    call thbc_walk
    test eax, eax
    jnz .tw_yes
    jmp .tw_loop
.tw_yes:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.tw_no:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC thbc_walk
