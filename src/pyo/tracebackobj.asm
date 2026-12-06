; tracebackobj.asm - the traceback OBJECT: what `e.__traceback__` is
;
; Implements the traceback type itself -- allocation, the three readable
; attributes, and the type object.  Raising, chaining, and the exception
; hierarchy live in exception.asm; formatting/rendering lives in
; src/traceback.asm.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

ASM_INIT

extern ap_malloc
extern ap_free
extern gc_alloc
extern gc_track
extern gc_untrack
extern gc_dealloc
extern obj_decref
extern obj_incref
extern obj_as_index
extern str_from_cstr
extern ap_strcmp
extern str_type
extern type_type
extern frame_object_type
extern none_singleton
extern set_exception
extern set_type_error_with_name
extern exc_AttributeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern obj_dealloc

section .text

;; ============================================================================
;; Traceback support
;; ============================================================================

;; ============================================================================
;; traceback_new() -> PyTracebackObject*
;; Allocates a new GC-tracked traceback with all fields zeroed.
;; ============================================================================
DEF_FUNC traceback_new, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov edi, PyTracebackObject_size
    lea rsi, [rel traceback_type]
    call gc_alloc
    mov rbx, rax
    mov qword [rbx + PyTracebackObject.tb_next], 0
    mov qword [rbx + PyTracebackObject.tb_lineno], 0
    mov qword [rbx + PyTracebackObject.tb_code], 0
    mov qword [rbx + PyTracebackObject.tb_lasti], 0
    mov qword [rbx + PyTracebackObject.tb_frame], 0
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC traceback_new

;; ============================================================================
;; traceback_dealloc(PyTracebackObject *tb) -> void
;; Untrack, release tb_code, tb_frame, iteratively walk tb_next, gc_dealloc.
;; ============================================================================
DEF_FUNC traceback_dealloc
    push rbx
    push r12
    mov rbx, rdi
.td_node:
    ; Iterative, not recursive: a traceback chain is as deep as the call
    ; stack was, and freeing it recursively would overflow on exactly the
    ; deep-recursion case that produced it.
    mov rdi, rbx
    call gc_untrack
    mov rdi, [rbx + PyTracebackObject.tb_code]
    test rdi, rdi
    jz .td_no_code
    mov qword [rbx + PyTracebackObject.tb_code], 0
    call obj_decref
.td_no_code:
    mov rdi, [rbx + PyTracebackObject.tb_frame]
    test rdi, rdi
    jz .td_no_frame
    mov qword [rbx + PyTracebackObject.tb_frame], 0
    call obj_decref
.td_no_frame:
    mov r12, [rbx + PyTracebackObject.tb_next]
    mov qword [rbx + PyTracebackObject.tb_next], 0
    mov rdi, rbx
    call gc_dealloc
    test r12, r12
    jz .td_done
    mov rdi, r12
    extern obj_decref_no_dealloc
    call obj_decref_no_dealloc
    test eax, eax
    jnz .td_done                   ; still referenced elsewhere
    mov rbx, r12
    jmp .td_node
.td_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC traceback_dealloc

;; ============================================================================
;; traceback_traverse(rdi = PyTracebackObject*, r14 = visitproc) -> void
;; ============================================================================
DEF_FUNC traceback_traverse, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyTracebackObject.tb_next]
    VISIT_PTR rdi
    mov rdi, [rbx + PyTracebackObject.tb_frame]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC traceback_traverse

;; ============================================================================
;; traceback_clear(rdi = PyTracebackObject*) -> void
;; ============================================================================
DEF_FUNC traceback_clear, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyTracebackObject.tb_next]
    test rdi, rdi
    jz .tcl_no_next
    mov qword [rbx + PyTracebackObject.tb_next], 0
    call obj_decref
.tcl_no_next:
    mov rdi, [rbx + PyTracebackObject.tb_frame]
    test rdi, rdi
    jz .tcl_done
    mov qword [rbx + PyTracebackObject.tb_frame], 0
    call obj_decref
.tcl_done:
    pop rbx
    leave
    ret
END_FUNC traceback_clear


;; ============================================================================
;; traceback_setattr(rdi = tb, rsi = name str, rdx = value Value, ecx = tag)
;;   -> rax = 0 on success; raises and does not return otherwise
;;
;; Only tb_next, and only a traceback or None -- which is all CPython's setter
;; accepts either.  unittest trims its own frames out of a failure's traceback
;; by walking to the last entry it wants and assigning None to that entry's
;; tb_next, so without this every assertion failure inside unittest reported
;; `AttributeError: cannot set attribute` instead of the failure.
;;
;; CPython also refuses a cycle (`tb.tb_next = tb` is a ValueError); so does
;; this, by walking the chain the new value would create.
;; ============================================================================
TBS_SELF  equ 8
TBS_NAME  equ 16
TBS_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC traceback_setattr, TBS_FRAME
    mov [rbp - TBS_SELF], rdi
    mov [rbp - TBS_NAME], rsi
    push rdx
    push rdx                    ; pad: ap_strcmp below is a call
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "tb_next"
    call ap_strcmp
    pop rdx
    pop rdx
    test eax, eax
    jnz .tbs_no_attr

    lea rcx, [rel none_singleton]
    cmp rdx, rcx
    je .tbs_clear
    V_TEST_PTR rdx, rax
    ja .tbs_bad
    mov rax, [rdx + PyObject.ob_type]
    lea rcx, [rel traceback_type]
    cmp rax, rcx
    jne .tbs_bad

    ; A traceback that reaches itself would make the chain infinite, and every
    ; walker of it -- the renderer included -- would never stop.
    mov rcx, rdx
.tbs_cycle:
    test rcx, rcx
    jz .tbs_no_cycle
    cmp rcx, [rbp - TBS_SELF]
    je .tbs_loop
    mov rcx, [rcx + PyTracebackObject.tb_next]
    jmp .tbs_cycle
.tbs_no_cycle:
    mov rdi, rdx
    call obj_incref
    jmp .tbs_store
.tbs_clear:
    xor edx, edx
.tbs_store:
    mov rax, [rbp - TBS_SELF]
    mov rcx, [rax + PyTracebackObject.tb_next]
    mov [rax + PyTracebackObject.tb_next], rdx
    test rcx, rcx
    jz .tbs_done
    mov rdi, rcx
    call obj_decref
.tbs_done:
    xor eax, eax
    leave
    ret

.tbs_loop:
    FAIL exc_ValueError_type, "traceback loop detected", .tbs_fail
.tbs_bad:
    ; Name what was actually assigned.  The message was a fixed 'NoneType',
    ; which is the one value this arm cannot be reached with -- None is the
    ; legal way to clear tb_next, handled above.
    mov rsi, rdx
    CSTRING rdi, `expected traceback object, got '\x01'`
    extern set_type_error_with_name
    call set_type_error_with_name
    jmp .tbs_fail
.tbs_no_attr:
    ; CPython is not uniform here and this follows it exactly: tb_lineno has a
    ; setter that refuses, tb_frame and tb_lasti are plain members, and a name
    ; that is not an attribute at all is an ordinary AttributeError.
    mov rdi, [rbp - TBS_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "tb_lineno"
    call ap_strcmp
    test eax, eax
    jz .tbs_not_writable
    mov rdi, [rbp - TBS_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "tb_frame"
    call ap_strcmp
    test eax, eax
    jz .tbs_readonly
    mov rdi, [rbp - TBS_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "tb_lasti"
    call ap_strcmp
    test eax, eax
    jz .tbs_readonly
    mov rdi, [rbp - TBS_SELF]
    mov rsi, [rbp - TBS_NAME]
    extern set_no_attribute_store
    call set_no_attribute_store
    jmp .tbs_fail
.tbs_not_writable:
    FAIL exc_AttributeError_type, \
        "attribute 'tb_lineno' of 'traceback' objects is not writable", .tbs_fail
.tbs_readonly:
    SET_EXC exc_AttributeError_type, "readonly attribute"
.tbs_fail:
    mov rax, -1                 ; tp_setattr: -1 with the exception pending
    leave
    ret
END_FUNC traceback_setattr

;; ============================================================================
;; traceback_getattr(PyTracebackObject *tb, PyStrObject *name) -> (rax, edx)
;; Handles tb_lineno, tb_next, tb_frame attributes.
;; ============================================================================
DEF_FUNC traceback_getattr
    push rbx
    push r12

    mov rbx, rdi            ; tb
    mov r12, rsi            ; name str

    ; Check "tb_lineno"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "tb_lineno"
    call ap_strcmp
    test eax, eax
    jz .tb_get_lineno

    ; Check "tb_next"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "tb_next"
    call ap_strcmp
    test eax, eax
    jz .tb_get_next

    ; Check "tb_frame"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "tb_frame"
    call ap_strcmp
    test eax, eax
    jz .tb_get_frame

    ; Check "tb_lasti"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "tb_lasti"
    call ap_strcmp
    test eax, eax
    jz .tb_get_lasti

    ; Not found
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.tb_get_lineno:
    mov rax, [rbx + PyTracebackObject.tb_lineno]
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.tb_get_next:
    mov rax, [rbx + PyTracebackObject.tb_next]
    test rax, rax
    jz .tb_return_none
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.tb_get_frame:
    mov rax, [rbx + PyTracebackObject.tb_frame]
    test rax, rax
    jz .tb_make_frame
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.tb_make_frame:
    mov rdi, [rbx + PyTracebackObject.tb_code]
    mov rsi, [rbx + PyTracebackObject.tb_lineno]
    mov rdx, [rbx + PyTracebackObject.tb_lasti]
    extern frameobj_from_code
    call frameobj_from_code
    test rax, rax
    jz .tb_return_none
    mov [rbx + PyTracebackObject.tb_frame], rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.tb_get_lasti:
    ; Stored as a byte offset into co_code (matching CPython, including -1).
    mov rax, [rbx + PyTracebackObject.tb_lasti]
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.tb_return_none:
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC traceback_getattr

;; ============================================================================
;; traceback_tp_new(rdi = type, rsi = args, rdx = nargs) -> rax = PyTracebackObject* or 0
;; Implements types.TracebackType(tb_next, tb_frame, tb_lasti, tb_lineno).
;; ============================================================================
TBN_ARGS   equ 8
TBN_NARGS  equ 16
TBN_KW     equ 24
TBN_NPOS   equ 32
TBN_V0     equ 40               ; tb_next
TBN_V1     equ 48               ; tb_frame
TBN_V2     equ 56               ; tb_lasti
TBN_V3     equ 64               ; tb_lineno
TBN_LASTI  equ 72
TBN_LINENO equ 80
TBN_FRAME  equ 96               ; + 4 pushes (32) = 128, 16-aligned
DEF_FUNC traceback_tp_new, TBN_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - TBN_ARGS], rsi
    mov [rbp - TBN_NARGS], rdx
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - TBN_KW], rax

    xor ecx, ecx                ; nkw
    test rax, rax
    jz .tbn_nkw_done
    mov rcx, [rax + PyTupleObject.ob_size]
.tbn_nkw_done:
    mov rax, rdx
    sub rax, rcx                ; npos = nargs - nkw
    cmp rax, 4
    ja .tbn_too_many
    mov [rbp - TBN_NPOS], rax

    ; Fill positional arguments into V0..V3, tracking presence in r14d.
    xor r14d, r14d
    xor ebx, ebx
.tbn_pos_loop:
    cmp rbx, rax
    jae .tbn_kw_start
    mov r8, [rsi + rbx*8]
    lea r9, [rbp - TBN_V0]
    mov r10, rbx
    neg r10
    mov [r9 + r10*8], r8
    mov ecx, ebx
    mov edx, 1
    shl edx, cl
    or r14d, edx
    inc rbx
    jmp .tbn_pos_loop

.tbn_kw_start:
    mov r12, [rbp - TBN_KW]
    test r12, r12
    jz .tbn_check_required
    mov r13, [r12 + PyTupleObject.ob_size]
    xor ebx, ebx
.tbn_kw_loop:
    cmp rbx, r13
    jae .tbn_check_required
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    lea rdi, [rdi + PyStrObject.data]
    push rdi
    sub rsp, 8
    CSTRING rsi, "tb_next"
    call ap_strcmp
    test eax, eax
    jz .tbn_kw_slot0
    mov rdi, [rsp + 8]
    CSTRING rsi, "tb_frame"
    call ap_strcmp
    test eax, eax
    jz .tbn_kw_slot1
    mov rdi, [rsp + 8]
    CSTRING rsi, "tb_lasti"
    call ap_strcmp
    test eax, eax
    jz .tbn_kw_slot2
    mov rdi, [rsp + 8]
    CSTRING rsi, "tb_lineno"
    call ap_strcmp
    test eax, eax
    jz .tbn_kw_slot3
    add rsp, 16
    FAIL exc_TypeError_type, "invalid keyword argument for TracebackType()", .tbn_fail

.tbn_kw_slot0:
    xor ecx, ecx
    jmp .tbn_kw_store
.tbn_kw_slot1:
    mov ecx, 1
    jmp .tbn_kw_store
.tbn_kw_slot2:
    mov ecx, 2
    jmp .tbn_kw_store
.tbn_kw_slot3:
    mov ecx, 3
.tbn_kw_store:
    add rsp, 16
    mov edx, 1
    shl edx, cl
    test r14d, edx
    jnz .tbn_dup_arg
    or r14d, edx
    mov rax, [rbp - TBN_NPOS]
    add rax, rbx
    mov rsi, [rbp - TBN_ARGS]
    mov r8, [rsi + rax*8]
    lea r9, [rbp - TBN_V0]
    movzx r10, cl
    neg r10
    mov [r9 + r10*8], r8
    inc rbx
    jmp .tbn_kw_loop

.tbn_check_required:
    cmp r14d, 0xF
    jne .tbn_missing_arg

    ; Validate tb_next: None or traceback
    mov rbx, [rbp - TBN_V0]
    lea rcx, [rel none_singleton]
    cmp rbx, rcx
    je .tbn_next_none
    V_TEST_PTR rbx, rax
    ja .tbn_bad_next
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel traceback_type]
    cmp rax, rcx
    jne .tbn_bad_next
    jmp .tbn_check_frame
.tbn_next_none:
    xor ebx, ebx
.tbn_check_frame:
    mov r12, [rbp - TBN_V1]
    V_TEST_PTR r12, rax
    ja .tbn_bad_frame
    mov rax, [r12 + PyObject.ob_type]
    lea rcx, [rel frame_object_type]
    cmp rax, rcx
    jne .tbn_bad_frame

    ; Validate tb_lasti and tb_lineno as integers (note -1 is valid!)
    mov rdi, [rbp - TBN_V2]
    call obj_as_index               ; err: checked via current_exception (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tbn_fail
    mov [rbp - TBN_LASTI], rax

    mov rdi, [rbp - TBN_V3]
    call obj_as_index               ; err: checked via current_exception (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tbn_fail
    mov [rbp - TBN_LINENO], rax

    ; Allocate GC-tracked traceback object
    mov edi, PyTracebackObject_size
    lea rsi, [rel traceback_type]
    call gc_alloc
    mov r13, rax

    mov [r13 + PyTracebackObject.tb_next], rbx
    test rbx, rbx
    jz .tbn_no_next_inc
    INCREF rbx
.tbn_no_next_inc:
    mov [r13 + PyTracebackObject.tb_frame], r12
    INCREF r12
    mov rax, [r12 + PyFrameObject.f_code]
    mov [r13 + PyTracebackObject.tb_code], rax
    test rax, rax
    jz .tbn_no_code_inc
    INCREF rax
.tbn_no_code_inc:
    mov rax, [rbp - TBN_LASTI]
    mov [r13 + PyTracebackObject.tb_lasti], rax
    mov rax, [rbp - TBN_LINENO]
    mov [r13 + PyTracebackObject.tb_lineno], rax

    mov rdi, r13
    call gc_track
    mov rax, r13
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tbn_too_many:
    FAIL exc_TypeError_type, "TracebackType() takes at most 4 arguments", .tbn_fail
.tbn_dup_arg:
    FAIL exc_TypeError_type, "argument for TracebackType() given by name and position", .tbn_fail
.tbn_missing_arg:
    FAIL exc_TypeError_type, "TracebackType() missing required argument", .tbn_fail
.tbn_bad_next:
    mov rsi, rbx
    CSTRING rdi, `expected traceback object or None, got '\x01'`
    call set_type_error_with_name
    jmp .tbn_fail
.tbn_bad_frame:
    mov rsi, r12
    CSTRING rdi, `TracebackType() argument 'tb_frame' must be frame, not \x01`
    call set_type_error_with_name
.tbn_fail:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC traceback_tp_new

;; ============================================================================
;; traceback_method_dir(rdi = args, rsi = nargs) -> list of 4 attribute names
;; Fails: 0
;; ============================================================================
TBD_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
global traceback_method_dir
DEF_FUNC traceback_method_dir, TBD_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .tbd_nargs
    extern list_new
    extern list_append
    extern str_from_cstr
    mov edi, 4
    call list_new
    mov rbx, rax
    lea r12, [rel tb_dir_names]
.tbd_loop:
    mov rdi, [r12]
    test rdi, rdi
    jz .tbd_done
    call str_from_cstr
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    call list_append            ; err: fresh 4-slot list cannot fail
    mov rdi, [rsp + 8]
    call obj_decref
    add rsp, 16
    add r12, 8
    jmp .tbd_loop
.tbd_done:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.tbd_nargs:
    SET_EXC exc_TypeError_type, "traceback.__dir__() takes no arguments"
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC traceback_method_dir

section .rodata
tb_dir_s0: db "tb_frame", 0
tb_dir_s1: db "tb_next", 0
tb_dir_s2: db "tb_lasti", 0
tb_dir_s3: db "tb_lineno", 0
align 8
tb_dir_names:
    dq tb_dir_s0, tb_dir_s1, tb_dir_s2, tb_dir_s3, 0
section .text

section .data
; Traceback type object (immortal)
align 8
global traceback_type
traceback_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq tb_type_name         ; tp_name
    dq PyTracebackObject_size ; tp_basicsize
    dq traceback_dealloc    ; tp_dealloc
    dq 0                    ; tp_repr
    dq 0                    ; tp_str
    dq 0                    ; tp_hash
    dq 0                    ; tp_call
    dq traceback_getattr    ; tp_getattr
    dq traceback_setattr    ; tp_setattr
    dq 0                    ; tp_richcompare
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq traceback_tp_new     ; tp_new
    dq 0                    ; tp_as_number
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    dq 0                    ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                    ; tp_bases
    dq traceback_traverse   ; tp_traverse
    dq traceback_clear      ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
tb_type_name: db "traceback", 0
