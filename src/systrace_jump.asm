; systrace_jump.asm - frame.f_lineno assignment (CPython Objects/frameobject.c).
;
; Implements CPython 3.12's typed stack-shape analysis (mark_stacks), line-start
; table (marklines / first_line_not_before), compatibility checks, and stack
; unwinding for frame.f_lineno = new_lineno inside a trace callback.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

ASM_INIT

extern ap_malloc
extern ap_free
extern cd_base_op
extern op_meta
extern opc_stack_effect_raw
extern int_type
extern int_to_i64
extern none_singleton
extern obj_decref
extern rbt_append_cstr
extern runtime_warn
extern set_exception
extern snprintf
extern exc_AttributeError_type
extern exc_MemoryError_type
extern exc_ValueError_type

; Stack slot kinds (3 bits each, matching CPython Objects/frameobject.c)
SJ_KIND_ITERATOR equ 1
SJ_KIND_EXCEPT   equ 2
SJ_KIND_OBJECT   equ 3
SJ_KIND_NULL     equ 4
SJ_KIND_LASTI    equ 5

SJ_UNINITIALIZED equ -2
SJ_OVERFLOWED    equ -1
SJ_EMPTY_STACK   equ 0
SJ_WILL_OVERFLOW equ 0x1000000000000000     ; 1ULL << (20 * 3)

section .text

;; ============================================================================
;; sj_push_value(rdi = int64_t stack, esi = kind) -> rax = new stack
;; ============================================================================
DEF_FUNC_BARE sj_push_value
    mov rax, SJ_WILL_OVERFLOW
    cmp rdi, rax                            ; unsigned: catches >= 2^60 and < 0
    jae .spv_ovf
    mov rax, rdi
    shl rax, 3
    or rax, rsi
    ret
.spv_ovf:
    mov rax, SJ_OVERFLOWED
    ret
END_FUNC sj_push_value

;; ============================================================================
;; sj_stack_swap(rdi = int64_t stack, esi = n) -> rax = swapped stack
;; ============================================================================
DEF_FUNC_BARE sj_stack_swap
    test rdi, rdi
    js .ssw_ret_self
    cmp esi, 1
    jle .ssw_ret_self
    lea ecx, [rsi - 1]
    lea ecx, [rcx + rcx*2]                  ; shift = 3 * (n - 1)
    cmp ecx, 60
    jae .ssw_ovf
    mov r8, rdi
    and r8d, 7                              ; top
    mov r9, rdi
    shr r9, cl
    and r9d, 7                              ; to_swap
    mov r10d, 7
    shl r10, cl
    not r10
    mov rax, rdi
    and rax, r10
    shl r8, cl
    or rax, r8
    and rax, ~7
    or rax, r9
    ret
.ssw_ret_self:
    mov rax, rdi
    ret
.ssw_ovf:
    mov rax, SJ_OVERFLOWED
    ret
END_FUNC sj_stack_swap

;; ============================================================================
;; sj_pop_to_level(rdi = int64_t stack, esi = level) -> rax = truncated stack
;; ============================================================================
DEF_FUNC_BARE sj_pop_to_level
    test esi, esi
    jle .spt_empty
    test rdi, rdi
    js .spt_self
    cmp esi, 21
    jae .spt_self
    lea ecx, [rsi - 1]
    lea ecx, [rcx + rcx*2]                  ; shift = 3 * (level - 1)
    mov r8d, 7
    shl r8, cl                              ; level_max_stack
    mov rax, rdi
.spt_loop:
    cmp rax, r8
    jle .spt_done
    sar rax, 3
    jmp .spt_loop
.spt_done:
    ret
.spt_empty:
    xor eax, eax
    ret
.spt_self:
    mov rax, rdi
    ret
END_FUNC sj_pop_to_level

;; ============================================================================
;; sj_read_lt_varint(r8 = cursor, r9 = end) -> ecx = uint, r8 advanced
;; ============================================================================
DEF_FUNC_BARE sj_read_lt_varint
    push rax
    push rdx
    xor eax, eax
    xor edx, edx
.srv_loop:
    cmp r8, r9
    jae .srv_done
    movzx r11d, byte [r8]
    inc r8
    mov r10d, r11d
    and r10d, 63
    push rcx
    mov ecx, edx
    shl r10, cl
    pop rcx
    or rax, r10
    add edx, 6
    test r11d, 64
    jnz .srv_loop
.srv_done:
    mov ecx, eax
    pop rdx
    pop rax
    ret
END_FUNC sj_read_lt_varint

;; ============================================================================
;; sj_read_lt_svarint(r8 = cursor, r9 = end) -> ecx = sint, r8 advanced
;; ============================================================================
DEF_FUNC_BARE sj_read_lt_svarint
    sub rsp, 8
    call sj_read_lt_varint
    add rsp, 8
    mov r11d, ecx
    shr ecx, 1
    test r11d, 1
    jz .srsv_done
    neg ecx
.srsv_done:
    ret
END_FUNC sj_read_lt_svarint

;; ============================================================================
;; sj_marklines(rdi = PyCodeObject*, esi = len_units)
;;   -> rax = int32_t* lines (length len_units, caller frees via ap_free) or 0
;; ============================================================================
SML_CODE  equ 8
SML_LEN   equ 16
SML_LINES equ 24
SML_TMP   equ 32                            ; a temporary held across a call
SML_FSIZE equ 32                            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sj_marklines, SML_FSIZE
    push rbx
    push r12
    mov [rbp - SML_CODE], rdi
    movsxd rsi, esi
    mov [rbp - SML_LEN], rsi

    lea rdi, [rsi*4]
    test rdi, rdi
    jnz .sml_alloc
    mov edi, 4
.sml_alloc:
    call ap_malloc
    test rax, rax
    jz .sml_oom
    mov [rbp - SML_LINES], rax

    ; Fill lines[0..len-1] = -1
    mov rcx, [rbp - SML_LEN]
    xor edx, edx
.sml_init:
    cmp rdx, rcx
    jae .sml_scan
    mov dword [rax + rdx*4], -1
    inc rdx
    jmp .sml_init

.sml_scan:
    mov rbx, [rbp - SML_CODE]
    mov r8, [rbx + PyCodeObject.co_linetable]
    test r8, r8
    jz .sml_done
    mov eax, [rbx + PyCodeObject.co_firstlineno]
    mov r9, [r8 + PyBytesObject.ob_size]
    lea r8, [r8 + PyBytesObject.data]
    add r9, r8
    xor r12d, r12d                          ; unit_off = 0
    mov ebx, -1                             ; last_line = -1

.sml_entry:
    cmp r8, r9
    jae .sml_done
    movzx ecx, byte [r8]
    inc r8
    test cl, 0x80
    jz .sml_done
    mov edx, ecx
    and edx, 7
    inc edx                                 ; entry length in code units
    shr ecx, 3
    and ecx, 0x0f

    cmp ecx, 15
    je .sml_noline
    cmp ecx, 14
    je .sml_long
    cmp ecx, 13
    je .sml_nocol
    cmp ecx, 10
    jb .sml_short
    sub ecx, 10
    add eax, ecx
    add r8, 2
    jmp .sml_record
.sml_short:
    inc r8
    jmp .sml_record
.sml_nocol:
    call sj_read_lt_svarint
    add eax, ecx
    jmp .sml_record
.sml_long:
    call sj_read_lt_svarint
    mov [rbp - SML_TMP], rcx
    call sj_read_lt_varint
    call sj_read_lt_varint
    call sj_read_lt_varint
    mov rcx, [rbp - SML_TMP]
    add eax, ecx

.sml_record:
    cmp eax, -1
    je .sml_advance
    cmp eax, ebx
    je .sml_advance
    cmp r12, [rbp - SML_LEN]
    jae .sml_advance
    mov rsi, [rbp - SML_LINES]
    mov [rsi + r12*4], eax
    mov ebx, eax
    jmp .sml_advance

.sml_noline:
    ; NO_LINE does not update last_line (matching _PyLineTable_NextAddressRange)
.sml_advance:
    add r12, rdx
    jmp .sml_entry

.sml_done:
    mov rax, [rbp - SML_LINES]
    pop r12
    pop rbx
    leave
    ret
.sml_oom:
    SET_EXC exc_MemoryError_type, "out of memory"
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sj_marklines

;; ============================================================================
;; sj_first_line_not_before(rdi = int32_t* lines, esi = len, edx = target)
;;   -> eax = smallest line >= target, or -1
;; ============================================================================
DEF_FUNC_BARE sj_first_line_not_before
    mov eax, 0x7FFFFFFF
    xor ecx, ecx
.flnb_loop:
    cmp ecx, esi
    jae .flnb_done
    mov r8d, [rdi + rcx*4]
    cmp r8d, edx
    jl .flnb_next
    cmp r8d, eax
    jge .flnb_next
    mov eax, r8d
.flnb_next:
    inc ecx
    jmp .flnb_loop
.flnb_done:
    cmp eax, 0x7FFFFFFF
    jne .flnb_ret
    mov eax, -1
.flnb_ret:
    ret
END_FUNC sj_first_line_not_before

;; ============================================================================
;; sj_mark_stacks(rdi = PyCodeObject*, esi = len_units)
;;   -> rax = int64_t* stacks (length len_units + 1, caller frees via ap_free) or 0
;; ============================================================================
SMS_CODE   equ 8
SMS_LEN    equ 16
SMS_STACKS equ 24
SMS_TODO   equ 32
SMS_NEXTI  equ 40
SMS_OPARG  equ 48
SMS_ETEND  equ 56
SMS_FSIZE  equ 64                           ; + 4 pushes = 96, 16-aligned
DEF_FUNC_LOCAL sj_mark_stacks, SMS_FSIZE
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SMS_CODE], rdi
    movsxd rsi, esi
    mov [rbp - SMS_LEN], rsi

    lea rdi, [rsi + 1]
    shl rdi, 3
    call ap_malloc
    test rax, rax
    jz .sms_oom
    mov [rbp - SMS_STACKS], rax
    mov r12, rax                            ; r12 = stacks[]

    ; stacks[0] = EMPTY_STACK (or Object for gen/coro/asyncgen), stacks[1..len] = UNINITIALIZED
    mov qword [r12], SJ_EMPTY_STACK
    mov rdx, [rbp - SMS_CODE]
    mov eax, [rdx + PyCodeObject.co_flags]
    test eax, CO_GENERATOR | CO_COROUTINE | CO_ASYNC_GENERATOR
    jz .sms_init_rest
    mov qword [r12], SJ_KIND_OBJECT
.sms_init_rest:
    mov rcx, [rbp - SMS_LEN]
    mov edx, 1
.sms_init_loop:
    cmp rdx, rcx
    ja .sms_outer
    mov qword [r12 + rdx*8], SJ_UNINITIALIZED
    inc rdx
    jmp .sms_init_loop

.sms_outer:
    mov qword [rbp - SMS_TODO], 1
.sms_while_todo:
    cmp qword [rbp - SMS_TODO], 0
    je .sms_done
    mov qword [rbp - SMS_TODO], 0

    ; Scan bytecode instructions i = 0..len-1
    mov r13, [rbp - SMS_CODE]
    lea r13, [r13 + PyCodeObject.co_code]   ; r13 = co_code bytes
    xor r14d, r14d                          ; r14 = i

.sms_instr_loop:
    cmp r14, [rbp - SMS_LEN]
    jae .sms_scan_et

    mov rbx, [r12 + r14*8]                  ; rbx = next_stack
    xor ecx, ecx                            ; ecx = oparg accumulator

    ; Decode base opcode (handling EXTENDED_ARG chain)
.sms_decode_op:
    movzx eax, byte [r13 + r14*2]
    lea r8, [rel cd_base_op]
    movzx edx, byte [r8 + rax]
    test edx, edx
    cmovnz eax, edx                         ; eax = base opcode
    cmp eax, OP_EXTENDED_ARG
    jne .sms_got_op
    movzx edx, byte [r13 + r14*2 + 1]
    shl ecx, 8
    or ecx, edx
    inc r14
    cmp r14, [rbp - SMS_LEN]
    jae .sms_scan_et
    mov [r12 + r14*8], rbx
    jmp .sms_decode_op

.sms_got_op:
    lea r8, [rel op_meta]
    movzx edx, byte [r8 + rax*4]            ; cache word count
    lea r9, [r14 + rdx + 1]                 ; next_i = i + caches + 1
    mov [rbp - SMS_NEXTI], r9

    cmp rbx, SJ_UNINITIALIZED
    je .sms_advance_i

    movzx edx, byte [r13 + r14*2 + 1]
    shl ecx, 8
    or ecx, edx
    mov [rbp - SMS_OPARG], rcx

    ; Dispatch opcode matching CPython frameobject.c:mark_stacks
    cmp eax, OP_POP_JUMP_IF_FALSE
    je .sms_pop_jump
    cmp eax, OP_POP_JUMP_IF_TRUE
    je .sms_pop_jump
    cmp eax, OP_POP_JUMP_IF_NONE
    je .sms_pop_jump
    cmp eax, OP_POP_JUMP_IF_NOT_NONE
    je .sms_pop_jump
    cmp eax, OP_SEND
    je .sms_send
    cmp eax, OP_JUMP_FORWARD
    je .sms_jump_fwd
    cmp eax, OP_JUMP_BACKWARD
    je .sms_jump_bwd
    cmp eax, OP_JUMP_BACKWARD_NO_INTERRUPT
    je .sms_jump_bwd
    cmp eax, OP_GET_ITER
    je .sms_get_iter
    cmp eax, OP_GET_AITER
    je .sms_get_iter
    cmp eax, OP_FOR_ITER
    je .sms_for_iter
    cmp eax, OP_END_ASYNC_FOR
    je .sms_end_async_for
    cmp eax, OP_PUSH_EXC_INFO
    je .sms_push_exc_info
    cmp eax, OP_POP_EXCEPT
    je .sms_pop_except
    cmp eax, OP_RETURN_VALUE
    je .sms_advance_i
    cmp eax, OP_RETURN_CONST
    je .sms_advance_i
    cmp eax, OP_RAISE_VARARGS
    je .sms_advance_i
    cmp eax, OP_RERAISE
    je .sms_advance_i
    cmp eax, OP_PUSH_NULL
    je .sms_push_null
    cmp eax, OP_LOAD_GLOBAL
    je .sms_load_global
    cmp eax, OP_LOAD_ATTR
    je .sms_load_attr
    cmp eax, OP_CALL
    je .sms_call
    cmp eax, OP_SWAP
    je .sms_swap
    cmp eax, OP_COPY
    je .sms_copy

    ; Default: apply PyCompile_OpcodeStackEffect(opcode, oparg)
    mov edi, eax
    mov esi, ecx
    call opc_stack_effect_raw
    cmp eax, -128
    je .sms_store_next
    mov ecx, eax
.sms_def_neg:
    test ecx, ecx
    jge .sms_def_pos
    sar rbx, 3
    inc ecx
    jmp .sms_def_neg
.sms_def_pos:
    test ecx, ecx
    jle .sms_store_next
    mov rdi, rbx
    mov esi, SJ_KIND_OBJECT
    call sj_push_value
    mov rbx, rax
    dec ecx
    jmp .sms_def_pos

.sms_pop_jump:
    sar rbx, 3
    mov rdx, [rbp - SMS_NEXTI]
    add rdx, [rbp - SMS_OPARG]
    cmp rdx, [rbp - SMS_LEN]
    jae .sms_store_next
    mov [r12 + rdx*8], rbx
    jmp .sms_store_next

.sms_send:
    ; j = oparg + i + INLINE_CACHE_ENTRIES_SEND + 1 == next_i + oparg
    mov rdx, [rbp - SMS_NEXTI]
    add rdx, [rbp - SMS_OPARG]
    cmp rdx, [rbp - SMS_LEN]
    jae .sms_store_next
    mov [r12 + rdx*8], rbx
    jmp .sms_store_next

.sms_jump_fwd:
    mov rdx, [rbp - SMS_NEXTI]
    add rdx, [rbp - SMS_OPARG]
    cmp rdx, [rbp - SMS_LEN]
    jae .sms_advance_i
    mov [r12 + rdx*8], rbx
    jmp .sms_advance_i

.sms_jump_bwd:
    lea rdx, [r14 + 1]
    sub rdx, [rbp - SMS_OPARG]
    js .sms_advance_i
    cmp rdx, [rbp - SMS_LEN]
    jae .sms_advance_i
    cmp qword [r12 + rdx*8], SJ_UNINITIALIZED
    jne .sms_jb_set
    cmp rdx, r14
    jae .sms_jb_set
    mov qword [rbp - SMS_TODO], 1
.sms_jb_set:
    mov [r12 + rdx*8], rbx
    jmp .sms_advance_i

.sms_get_iter:
    sar rbx, 3
    mov rdi, rbx
    mov esi, SJ_KIND_ITERATOR
    call sj_push_value
    mov rbx, rax
    jmp .sms_store_next

.sms_for_iter:
    mov rdi, rbx
    mov esi, SJ_KIND_OBJECT
    call sj_push_value
    mov rbx, rax
    ; j = oparg + 1 + INLINE_CACHE_ENTRIES_FOR_ITER + i == next_i + oparg
    mov rdx, [rbp - SMS_NEXTI]
    add rdx, [rbp - SMS_OPARG]
    cmp rdx, [rbp - SMS_LEN]
    jae .sms_store_next
    mov [r12 + rdx*8], rbx
    jmp .sms_store_next

.sms_end_async_for:
    sar rbx, 3
    sar rbx, 3
    jmp .sms_store_next

.sms_push_exc_info:
    mov rdi, rbx
    mov esi, SJ_KIND_EXCEPT
    call sj_push_value
    mov rbx, rax
    jmp .sms_store_next

.sms_pop_except:
    sar rbx, 3
    jmp .sms_store_next

.sms_push_null:
    mov rdi, rbx
    mov esi, SJ_KIND_NULL
    call sj_push_value
    mov rbx, rax
    jmp .sms_store_next

.sms_load_global:
    test byte [rbp - SMS_OPARG], 1
    jz .sms_lg_obj
    mov rdi, rbx
    mov esi, SJ_KIND_NULL
    call sj_push_value
    mov rbx, rax
.sms_lg_obj:
    mov rdi, rbx
    mov esi, SJ_KIND_OBJECT
    call sj_push_value
    mov rbx, rax
    jmp .sms_store_next

.sms_load_attr:
    test byte [rbp - SMS_OPARG], 1
    jz .sms_store_next
    sar rbx, 3
    mov rdi, rbx
    mov esi, SJ_KIND_NULL
    call sj_push_value
    mov rdi, rax
    mov esi, SJ_KIND_OBJECT
    call sj_push_value
    mov rbx, rax
    jmp .sms_store_next

.sms_call:
    mov rcx, [rbp - SMS_OPARG]
    add rcx, 2
.sms_call_pop:
    test rcx, rcx
    jz .sms_call_push
    sar rbx, 3
    dec rcx
    jmp .sms_call_pop
.sms_call_push:
    mov rdi, rbx
    mov esi, SJ_KIND_OBJECT
    call sj_push_value
    mov rbx, rax
    jmp .sms_store_next

.sms_swap:
    mov rdi, rbx
    mov esi, [rbp - SMS_OPARG]
    call sj_stack_swap
    mov rbx, rax
    jmp .sms_store_next

.sms_copy:
    mov esi, [rbp - SMS_OPARG]
    lea ecx, [rsi - 1]
    lea ecx, [rcx + rcx*2]
    xor esi, esi
    cmp ecx, 63
    jae .sms_copy_push
    mov rax, rbx
    sar rax, cl
    and eax, 7
    mov esi, eax
.sms_copy_push:
    mov rdi, rbx
    call sj_push_value
    mov rbx, rax

.sms_store_next:
    mov r9, [rbp - SMS_NEXTI]
    cmp r9, [rbp - SMS_LEN]
    ja .sms_advance_i
    mov [r12 + r9*8], rbx
.sms_advance_i:
    mov r14, [rbp - SMS_NEXTI]
    jmp .sms_instr_loop

.sms_scan_et:
    ; Scan co_exceptiontable and seed handler entry stack shapes
    mov rax, [rbp - SMS_CODE]
    mov rax, [rax + PyCodeObject.co_exceptiontable]
    test rax, rax
    jz .sms_while_todo
    mov rcx, [rax + PyBytesObject.ob_size]
    test rcx, rcx
    jz .sms_while_todo
    lea rbx, [rax + PyBytesObject.data]     ; cursor
    add rcx, rbx
    mov [rbp - SMS_ETEND], rcx

.sms_et_loop:
    cmp rbx, [rbp - SMS_ETEND]
    jae .sms_while_todo
    call .sms_et_varint
    mov r8d, eax                            ; start_offset
    call .sms_et_varint                     ; size (unused)
    call .sms_et_varint
    mov r9d, eax                            ; handler
    call .sms_et_varint
    mov r10d, eax                           ; depth_and_lasti

    cmp r8, [rbp - SMS_LEN]
    jae .sms_et_loop
    cmp r9, [rbp - SMS_LEN]
    jae .sms_et_loop
    mov rdi, [r12 + r8*8]                   ; stacks[start_offset]
    cmp rdi, SJ_UNINITIALIZED
    je .sms_et_loop
    cmp qword [r12 + r9*8], SJ_UNINITIALIZED
    jne .sms_et_loop

    mov qword [rbp - SMS_TODO], 1
    mov esi, r10d
    shr esi, 1                              ; level = depth_and_lasti >> 1
    call sj_pop_to_level
    test r10d, 1                            ; lasti?
    jz .sms_et_push_exc
    mov rdi, rax
    mov esi, SJ_KIND_LASTI
    call sj_push_value
.sms_et_push_exc:
    mov rdi, rax
    mov esi, SJ_KIND_EXCEPT
    call sj_push_value
    mov [r12 + r9*8], rax
    jmp .sms_et_loop

.sms_done:
    mov rax, r12
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sms_oom:
    SET_EXC exc_MemoryError_type, "out of memory"
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Local MSB-first varint reader for co_exceptiontable (rbx = cursor -> eax = val)
.sms_et_varint:
    xor eax, eax
    cmp rbx, [rbp - SMS_ETEND]
    jae .sms_ev_done
    movzx edx, byte [rbx]
    inc rbx
    mov eax, edx
    and eax, 0x3F
.sms_ev_more:
    test edx, 0x40
    jz .sms_ev_done
    cmp rbx, [rbp - SMS_ETEND]
    jae .sms_ev_done
    movzx edx, byte [rbx]
    inc rbx
    shl eax, 6
    mov ecx, edx
    and ecx, 0x3F
    or eax, ecx
    jmp .sms_ev_more
.sms_ev_done:
    ret
END_FUNC sj_mark_stacks

;; ============================================================================
;; sj_compatible_stack(rdi = from_stack, rsi = to_stack) -> eax = 1 / 0
;; ============================================================================
DEF_FUNC_BARE sj_compatible_stack
    test rdi, rdi
    js .scs_no
    test rsi, rsi
    js .scs_no
.scs_pop:
    cmp rdi, rsi
    jle .scs_cmp
    sar rdi, 3
    jmp .scs_pop
.scs_cmp:
    test rdi, rdi
    jz .scs_tail
    mov eax, edi
    and eax, 7                              ; from_top
    mov edx, esi
    and edx, 7                              ; to_top
    test edx, edx
    jz .scs_no
    cmp edx, SJ_KIND_OBJECT
    je .scs_to_obj
    cmp edx, SJ_KIND_NULL
    je .scs_next                            ; anything compatible with Null target
    cmp eax, edx
    jne .scs_no
    jmp .scs_next
.scs_to_obj:
    cmp eax, SJ_KIND_NULL
    je .scs_no
.scs_next:
    sar rdi, 3
    sar rsi, 3
    jmp .scs_cmp
.scs_tail:
    xor eax, eax
    test rsi, rsi
    sete al
    ret
.scs_no:
    xor eax, eax
    ret
END_FUNC sj_compatible_stack

;; ============================================================================
;; sj_explain_incompatible_stack(rdi = to_stack) -> rax = const char*
;; ============================================================================
DEF_FUNC_BARE sj_explain_incompatible_stack
    cmp rdi, SJ_OVERFLOWED
    je .seis_ovf
    cmp rdi, SJ_UNINITIALIZED
    je .seis_uninit
    mov eax, edi
    and eax, 7
    cmp eax, SJ_KIND_EXCEPT
    je .seis_except
    cmp eax, SJ_KIND_LASTI
    je .seis_lasti
    cmp eax, SJ_KIND_ITERATOR
    je .seis_iter
    CSTRING rax, "incompatible stacks"
    ret
.seis_ovf:
    CSTRING rax, "stack is too deep to analyze"
    ret
.seis_uninit:
    CSTRING rax, "can't jump into an exception handler, or code may be unreachable"
    ret
.seis_except:
    CSTRING rax, "can't jump into an 'except' block as there's no exception"
    ret
.seis_lasti:
    CSTRING rax, "can't jump into a re-raising block as there's no location"
    ret
.seis_iter:
    CSTRING rax, "can't jump into the body of a for loop"
    ret
END_FUNC sj_explain_incompatible_stack

;; ============================================================================
;; systrace_fill_unbound_locals(rdi = PyFrame *f) -> eax = 1 ok, 0 raised
;;
;; Emits RuntimeWarning("assigning None to N unbound local[s]") FIRST (so a
;; warning-as-error aborts before mutating the frame), then assigns None to
;; every currently unbound plain fast local (CO_FAST_LOCAL without CO_FAST_CELL).
;; ============================================================================
SFU_CNT   equ 16
SFU_BUF   equ 112                           ; 96-byte message buffer at [rbp-112]
SFU_FRAME equ 120                           ; + 1 push = 128, 16-aligned
DEF_FUNC_LOCAL systrace_fill_unbound_locals, SFU_FRAME
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyFrame.code]
    test rax, rax
    jz .sfu_ok
    mov r8, [rax + PyCodeObject.co_localspluskinds]
    test r8, r8
    jz .sfu_ok
    mov ecx, [rbx + PyFrame.nlocalsplus]
    mov r9, [r8 + PyBytesObject.ob_size]
    cmp rcx, r9
    jbe .sfu_have_n
    mov rcx, r9
.sfu_have_n:
    lea r8, [r8 + PyBytesObject.data]
    xor r9d, r9d
    xor r10d, r10d                          ; unbound count
.sfu_count:
    cmp r9, rcx
    jae .sfu_done_count
    movzx edx, byte [r8 + r9]
    and edx, CO_FAST_LOCAL | CO_FAST_CELL
    cmp edx, CO_FAST_LOCAL
    jne .sfu_cnext
    cmp qword [rbx + PyFrame.localsplus + r9*8], 0
    jne .sfu_cnext
    inc r10
.sfu_cnext:
    inc r9
    jmp .sfu_count

.sfu_done_count:
    test r10, r10
    jz .sfu_ok
    mov [rbp - SFU_CNT], r10
    lea rdi, [rbp - SFU_BUF]
    CSTRING rsi, "assigning None to "
    call rbt_append_cstr
    mov rdi, rax
    mov rax, [rbp - SFU_CNT]
    call .sfu_append_u64
    mov rdi, rax
    CSTRING rsi, " unbound local"
    cmp qword [rbp - SFU_CNT], 1
    je .sfu_sing
    CSTRING rsi, " unbound locals"
.sfu_sing:
    call rbt_append_cstr
    lea rdi, [rbp - SFU_BUF]
    call runtime_warn
    test eax, eax
    jz .sfu_fail

    ; Second pass: write None to every unbound plain fast local
    mov rax, [rbx + PyFrame.code]
    mov r8, [rax + PyCodeObject.co_localspluskinds]
    mov ecx, [rbx + PyFrame.nlocalsplus]
    mov r9, [r8 + PyBytesObject.ob_size]
    cmp rcx, r9
    jbe .sfu_have_n2
    mov rcx, r9
.sfu_have_n2:
    lea r8, [r8 + PyBytesObject.data]
    xor r9d, r9d
    lea r11, [rel none_singleton]
.sfu_fill:
    cmp r9, rcx
    jae .sfu_ok
    movzx edx, byte [r8 + r9]
    and edx, CO_FAST_LOCAL | CO_FAST_CELL
    cmp edx, CO_FAST_LOCAL
    jne .sfu_fnext
    cmp qword [rbx + PyFrame.localsplus + r9*8], 0
    jne .sfu_fnext
    mov [rbx + PyFrame.localsplus + r9*8], r11
.sfu_fnext:
    inc r9
    jmp .sfu_fill

.sfu_ok:
    mov eax, 1
    pop rbx
    leave
    ret
.sfu_fail:
    xor eax, eax
    pop rbx
    leave
    ret

.sfu_append_u64:
    mov ecx, 10
    mov r8, rdi
.sfu_div:
    xor edx, edx
    div rcx
    add dl, '0'
    mov [rdi], dl
    inc rdi
    test rax, rax
    jnz .sfu_div
    mov byte [rdi], 0
    lea r9, [rdi - 1]
.sfu_rev:
    cmp r8, r9
    jae .sfu_rev_done
    mov al, [r8]
    mov dl, [r9]
    mov [r8], dl
    mov [r9], al
    inc r8
    dec r9
    jmp .sfu_rev
.sfu_rev_done:
    mov rax, rdi
    ret
END_FUNC systrace_fill_unbound_locals

;; ============================================================================
;; systrace_set_lineno(rdi = PyFrameObject*, rsi = new_lineno Value or 0)
;;   -> eax = 0 on success, -1 with exception pending
;; Fails: -1
;; ============================================================================
SSL_FOBJ   equ 8
SSL_VAL    equ 16
SSL_FRAME  equ 24
SSL_CODE   equ 32
SSL_REQLN  equ 40                           ; originally requested line
SSL_NEWLN  equ 48                           ; resolved first_line_not_before
SSL_NUNITS equ 56                           ; len in code units
SSL_SRC    equ 64                           ; current offset in code units
SSL_LINES  equ 72                           ; int32_t* from sj_marklines
SSL_STACKS equ 80                           ; int64_t* from sj_mark_stacks
SSL_SSTACK equ 88                           ; start_stack
SSL_BSTACK equ 96                           ; best_stack
SSL_BADDR  equ 104                          ; best_addr
SSL_ERR    equ 112                          ; err (-1 / 0 / 1)
SSL_MSG    equ 120                          ; const char* error message
SSL_ERRBUF equ 248                          ; 128B formatted ValueError buffer
SSL_FSIZE  equ 256                          ; + 4 pushes = 288, 16-aligned

global systrace_set_lineno
DEF_FUNC systrace_set_lineno, SSL_FSIZE
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SSL_FOBJ], rdi
    mov [rbp - SSL_VAL], rsi
    mov qword [rbp - SSL_LINES], 0
    mov qword [rbp - SSL_STACKS], 0
    test rsi, rsi
    jz .ssl_del_err

    ; 1. Exact int check (PyLong_CheckExact -> ValueError, NOT TypeError)
    V_IS_INT rsi, rax
    jae .ssl_int_ok
    V_TEST_PTR rsi, rax
    ja .ssl_not_int
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel int_type]
    cmp rax, rcx
    jne .ssl_not_int
.ssl_int_ok:

    ; 2. Must be inside a trace callback on the currently executing frame.
    cmp qword [gs:ThreadState.tracing_depth], 0
    je .ssl_only_in_trace
    mov rbx, [rbp - SSL_FOBJ]
    mov r12, [rbx + PyFrameObject.f_frame]
    test r12, r12
    jz .ssl_only_in_trace
    cmp r12, [gs:ThreadState.ts_trace_frame]
    jne .ssl_only_in_trace
    mov [rbp - SSL_FRAME], r12

    mov rax, [gs:ThreadState.ts_trace_event]
    cmp rax, 1
    je .ssl_from_call
    cmp rax, 2
    jne .ssl_only_line

    ; 3. Convert exact int to 32-bit signed int (ValueError on overflow)
    mov rdi, [rbp - SSL_VAL]
    call int_to_i64
    cmp qword [gs:ThreadState.current_exception], 0
    jne .ssl_overflow_clear
    movsxd rcx, eax
    cmp rax, rcx
    jne .ssl_out_of_range
    mov [rbp - SSL_REQLN], rax

    ; 4. Bounds check against co_firstlineno
    mov r13, [r12 + PyFrame.code]
    test r13, r13
    jz .ssl_only_in_trace
    mov [rbp - SSL_CODE], r13

    movsxd rcx, dword [r13 + PyCodeObject.co_firstlineno]
    cmp rax, rcx
    jl .ssl_before

    mov eax, [r13 + PyCodeObject.co_code_len]
    shr eax, 1
    mov [rbp - SSL_NUNITS], rax

    ; Current offset in code units
    mov rax, [r12 + PyFrame.disp_ip]
    lea rcx, [r13 + PyCodeObject.co_code]
    sub rax, rcx
    shr rax, 1
    mov [rbp - SSL_SRC], rax

    ; 5. marklines + first_line_not_before
    mov rdi, r13
    mov esi, [rbp - SSL_NUNITS]
    call sj_marklines
    test rax, rax
    jz .ssl_fail
    mov [rbp - SSL_LINES], rax

    mov rdi, rax
    mov esi, [rbp - SSL_NUNITS]
    mov edx, [rbp - SSL_REQLN]
    call sj_first_line_not_before
    test eax, eax
    js .ssl_after
    movsxd rax, eax
    mov [rbp - SSL_NEWLN], rax

    ; 6. mark_stacks
    mov rdi, r13
    mov esi, [rbp - SSL_NUNITS]
    call sj_mark_stacks
    test rax, rax
    jz .ssl_fail_free
    mov [rbp - SSL_STACKS], rax

    ; 7. Select best compatible target address on resolved new_lineno
    mov qword [rbp - SSL_BSTACK], SJ_OVERFLOWED
    mov qword [rbp - SSL_BADDR], -1
    mov rcx, [rbp - SSL_SRC]
    cmp rcx, [rbp - SSL_NUNITS]
    jae .ssl_src_uninit
    mov rdx, [rax + rcx*8]
    jmp .ssl_have_sstack
.ssl_src_uninit:
    mov rdx, SJ_UNINITIALIZED
.ssl_have_sstack:
    mov [rbp - SSL_SSTACK], rdx
    mov qword [rbp - SSL_ERR], -1
    CSTRING r8, "cannot find bytecode for specified line"
    mov [rbp - SSL_MSG], r8

    mov r14, [rbp - SSL_LINES]
    mov rbx, [rbp - SSL_STACKS]
    xor r12d, r12d                          ; i = 0
.ssl_pick_loop:
    cmp r12, [rbp - SSL_NUNITS]
    jae .ssl_pick_done
    mov eax, [r14 + r12*4]
    cmp rax, [rbp - SSL_NEWLN]
    jne .ssl_pick_next
    mov r13, [rbx + r12*8]                  ; target_stack
    mov rdi, [rbp - SSL_SSTACK]
    mov rsi, r13
    call sj_compatible_stack
    test eax, eax
    jz .ssl_pick_incompat
    mov qword [rbp - SSL_ERR], 0
    cmp r13, [rbp - SSL_BSTACK]
    jle .ssl_pick_next
    mov [rbp - SSL_BSTACK], r13
    mov [rbp - SSL_BADDR], r12
    jmp .ssl_pick_next

.ssl_pick_incompat:
    cmp qword [rbp - SSL_ERR], 0
    jge .ssl_pick_next
    mov rax, [rbp - SSL_SSTACK]
    cmp rax, SJ_OVERFLOWED
    je .ssl_msg_ovf
    cmp rax, SJ_UNINITIALIZED
    je .ssl_msg_uninit
    mov rdi, r13
    call sj_explain_incompatible_stack
    mov [rbp - SSL_MSG], rax
    mov qword [rbp - SSL_ERR], 1
    jmp .ssl_pick_next
.ssl_msg_ovf:
    CSTRING rax, "stack to deep to analyze"
    mov [rbp - SSL_MSG], rax
    jmp .ssl_pick_next
.ssl_msg_uninit:
    CSTRING rax, "can't jump from unreachable code"
    mov [rbp - SSL_MSG], rax
.ssl_pick_next:
    inc r12
    jmp .ssl_pick_loop

.ssl_pick_done:
    ; Free temporary arrays before emitting warnings or raising
    mov rdi, [rbp - SSL_STACKS]
    call ap_free
    mov qword [rbp - SSL_STACKS], 0
    mov rdi, [rbp - SSL_LINES]
    call ap_free
    mov qword [rbp - SSL_LINES], 0

    cmp qword [rbp - SSL_ERR], 0
    jne .ssl_err_msg

    ; 8. Warn and bind unbound plain fast locals before mutating value stack
    mov r12, [rbp - SSL_FRAME]
    cmp qword [r12 + PyFrame.locals], 0
    jne .ssl_unwind
    mov rdi, r12
    call systrace_fill_unbound_locals
    test eax, eax
    jz .ssl_fail

.ssl_unwind:
    ; 9. Unwind value stack from start_stack down to best_stack
    mov r13, [rbp - SSL_SSTACK]             ; cur_stack
    mov r14, [rbp - SSL_BSTACK]             ; best_stack
.ssl_uw_loop:
    cmp r13, r14
    jle .ssl_uw_exc_depth
    mov rax, [r12 + PyFrame.disp_sp]
    cmp rax, [r12 + PyFrame.stack_base]
    jbe .ssl_uw_shift
    sub rax, 8
    mov [r12 + PyFrame.disp_sp], rax
    mov rbx, [rax]                          ; popped Value

    mov eax, r13d
    and eax, 7
    cmp eax, SJ_KIND_EXCEPT
    jne .ssl_uw_decref

    ; Popped an Except slot: stage restored handled_exception for eval_hook_thunk
    cmp qword [gs:ThreadState.ts_jump_exc_dirty], 0
    je .ssl_uw_stage
    mov rdi, [gs:ThreadState.ts_jump_new_exc]
    mov qword [gs:ThreadState.ts_jump_new_exc], 0
    test rdi, rdi
    jz .ssl_uw_stage
    call obj_decref
.ssl_uw_stage:
    mov qword [gs:ThreadState.ts_jump_exc_dirty], 1
    lea rdx, [rel none_singleton]
    cmp rbx, rdx
    je .ssl_uw_exc_null
    mov [gs:ThreadState.ts_jump_new_exc], rbx
    jmp .ssl_uw_shift
.ssl_uw_exc_null:
    mov qword [gs:ThreadState.ts_jump_new_exc], 0
    mov rdi, rbx
    call obj_decref
    jmp .ssl_uw_shift

.ssl_uw_decref:
    XDECREF_V rbx, rdx
.ssl_uw_shift:
    sar r13, 3
    jmp .ssl_uw_loop

.ssl_uw_exc_depth:
    ; Clamp PyFrame.exc_depth to the number of Except slots remaining in best_stack
    xor ecx, ecx
    mov rax, r14
.ssl_cnt_exc:
    test rax, rax
    jle .ssl_cnt_done
    mov edx, eax
    and edx, 7
    cmp edx, SJ_KIND_EXCEPT
    jne .ssl_cnt_next
    inc ecx
.ssl_cnt_next:
    sar rax, 3
    jmp .ssl_cnt_exc
.ssl_cnt_done:
    cmp [r12 + PyFrame.exc_depth], ecx
    jle .ssl_commit_ip
    mov [r12 + PyFrame.exc_depth], ecx

.ssl_commit_ip:
    mov r13, [rbp - SSL_CODE]
    mov rcx, [rbp - SSL_BADDR]
    lea rax, [r13 + PyCodeObject.co_code]
    lea rax, [rax + rcx*2]
    mov [r12 + PyFrame.disp_ip], rax
    mov rbx, [rbp - SSL_FOBJ]
    lea rdx, [rcx * 2]
    mov [rbx + PyFrameObject.f_lasti], rdx
    mov rax, [rbp - SSL_NEWLN]
    mov [rbx + PyFrameObject.f_lineno], rax
    mov [rbx + PyFrameObject.ft_line], rax
    mov [rbx + PyFrameObject.ft_prev], rcx
    mov [gs:ThreadState.ts_jump_pending], r12
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ssl_del_err:
    SET_EXC exc_AttributeError_type, "cannot delete attribute"
    jmp .ssl_fail
.ssl_not_int:
    SET_EXC exc_ValueError_type, "lineno must be an integer"
    jmp .ssl_fail
.ssl_overflow_clear:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    test rdi, rdi
    jz .ssl_out_of_range
    call obj_decref
.ssl_out_of_range:
    SET_EXC exc_ValueError_type, "lineno out of range"
    jmp .ssl_fail
.ssl_only_in_trace:
    SET_EXC exc_ValueError_type, "f_lineno can only be set in a trace function"
    jmp .ssl_fail
.ssl_from_call:
    SET_EXC exc_ValueError_type, "can't jump from the 'call' trace event of a new frame"
    jmp .ssl_fail
.ssl_only_line:
    SET_EXC exc_ValueError_type, "can only jump from a 'line' trace event"
    jmp .ssl_fail
.ssl_before:
    lea rdi, [rbp - SSL_ERRBUF]
    mov esi, 120
    CSTRING rdx, "line %ld comes before the current code block"
    mov rcx, [rbp - SSL_REQLN]
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rbp - SSL_ERRBUF]
    call set_exception
    jmp .ssl_fail
.ssl_after:
    lea rdi, [rbp - SSL_ERRBUF]
    mov esi, 120
    CSTRING rdx, "line %ld comes after the current code block"
    mov rcx, [rbp - SSL_REQLN]
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rbp - SSL_ERRBUF]
    call set_exception
    jmp .ssl_fail_free
.ssl_err_msg:
    lea rdi, [rel exc_ValueError_type]
    mov rsi, [rbp - SSL_MSG]
    call set_exception
    jmp .ssl_fail
.ssl_fail_free:
    mov rdi, [rbp - SSL_STACKS]
    test rdi, rdi
    jz .ssl_ff_lines
    call ap_free
.ssl_ff_lines:
    mov rdi, [rbp - SSL_LINES]
    test rdi, rdi
    jz .ssl_fail
    call ap_free
.ssl_fail:
    mov eax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC systrace_set_lineno
