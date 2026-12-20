; valtest.asm - Self-test for the NaN-boxed Value encoding
;
; Reachable via `./apython --selftest-value`.  Encoding bugs in a NaN box are
; near-impossible to diagnose from Python-level symptoms (a mis-tagged value
; simply segfaults somewhere unrelated), so the boundary cases are checked
; directly against the encoder and classification macros here.
;
; value_selftest() -> rax = 0 on success, else a nonzero case id of the form
;                     (group_number * 1000 + case_index + 1).

%include "macros.inc"
%include "object.inc"

extern float_type
extern sys_write
extern int_to_i64
extern int_unwrap
extern obj_dealloc
extern val_from_i64
extern val_from_i64_p
extern val_to_i64
extern bool_true

section .rodata

; --- Group 1: integers.  (value, 1 = expect immediate / 0 = expect boxed)
align 16
int_cases:
    dq 0,                    1
    dq 1,                    1
    dq -1,                   1
%ifdef INT_STRESS_BOX
    dq INT_STRESS_BOX - 1,   1      ; largest immediate under INT_STRESS_BOX
    dq -(INT_STRESS_BOX - 1), 1     ; smallest immediate under INT_STRESS_BOX
    dq INT_STRESS_BOX,       0      ; first positive boxed under INT_STRESS_BOX
    dq -INT_STRESS_BOX,      0      ; first negative boxed under INT_STRESS_BOX
    dq 0x0003ffffffffffff,   0      ; 2^50 - 1 (boxed under INT_STRESS_BOX)
    dq 0xfffc000000000000,   0      ; -2^50    (boxed under INT_STRESS_BOX)
%else
    dq 0x0003ffffffffffff,   1      ; 2^50 - 1  (largest immediate)
    dq 0xfffc000000000000,   1      ; -2^50     (smallest immediate)
%endif
    dq 0x0004000000000000,   0      ; 2^50      (first boxed)
    dq 0xfffbffffffffffff,   0      ; -2^50 - 1 (first boxed)
    dq 4611686018427387904,  0      ; 2^62
    dq -4611686018427387904, 0      ; -2^62
    dq 0x7fffffffffffffff,   0      ; INT64_MAX
    dq 0x8000000000000000,   0      ; INT64_MIN
int_cases_end:
INT_CASE_COUNT equ (int_cases_end - int_cases) / 16

; --- Group 2: floats.  (raw double bits, what V_FROM_F64_TMP decodes to).
; V_FROM_F64 keeps every bit: a NaN goes to the heap.
align 16
float_cases:
    dq 0x0000000000000000, 0x0000000000000000   ; +0.0
    dq 0x8000000000000000, 0x8000000000000000   ; -0.0
    dq 0x3ff0000000000000, 0x3ff0000000000000   ; 1.0
    dq 0xbff0000000000000, 0xbff0000000000000   ; -1.0
    dq 0x0000000000000001, 0x0000000000000001   ; smallest subnormal
    dq 0x800fffffffffffff, 0x800fffffffffffff   ; largest negative subnormal
    dq 0x7fefffffffffffff, 0x7fefffffffffffff   ; DBL_MAX
    dq 0xffefffffffffffff, 0xffefffffffffffff   ; -DBL_MAX
    dq 0x7ff0000000000000, 0x7ff0000000000000   ; +inf
    dq 0xfff0000000000000, 0xfff0000000000000   ; -inf
    dq 0x7ff8000000000000, 0x7ff8000000000000   ; quiet NaN
    dq 0x7fffffffffffffff, 0x7fffffffffffffff   ; positive NaN, max payload
    dq 0xfff0000000000001, 0xfff0000000000001   ; negative NaN below V_NAN_LIM
    dq 0xfff0ffffffffffff, 0xfff0ffffffffffff   ; negative NaN, last one below tag space
    dq 0xfff1000000000000, 0x7ff8000000000000   ; first NaN in tag space
    dq 0xfff8000000000000, 0x7ff8000000000000   ; x86 default QNaN (inf - inf)
    dq 0xffffffffffffffff, 0x7ff8000000000000   ; all-ones NaN
float_cases_end:
FLOAT_CASE_COUNT equ (float_cases_end - float_cases) / 16

msg_ok:     db "value selftest: OK", 10
msg_ok_len  equ $ - msg_ok
msg_fail:   db "value selftest: FAILED case "
msg_fail_len equ $ - msg_fail

section .bss
fail_buf:   resb 32

section .text

;; ============================================================================
;; value_selftest() -> rax: 0 on success, else the failing case id
;; ============================================================================
DEF_FUNC_LOCAL value_selftest, 8            ; 5 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    ; ---------------------------------------------------------------- group 1
    ; Integers: val_from_i64, V_IS_INT, V_IS_FLOAT, V_TEST_PTR, V_TO_I64,
    ; val_to_i64, int_unwrap.
    xor r12, r12                    ; case index
.int_loop:
    cmp r12, INT_CASE_COUNT
    jae .int_done

    mov rdx, r12
    shl rdx, 4                      ; 16 bytes per case
    lea rax, [rel int_cases]
    mov r13, [rax + rdx]            ; the int64 under test
    mov r14, [rax + rdx + 8]        ; 1 = expect immediate

    mov rdi, r13
    call val_from_i64
    mov rbx, rax                    ; rbx = encoded Value

    test r14, r14
    jz .int_expect_boxed

    ; Expect an immediate: V_IS_INT=true, V_IS_FLOAT=false, V_TEST_PTR=false.
    V_IS_INT rbx, rcx
    jb .int_fail
    V_IS_FLOAT rbx, rcx
    jb .int_fail
    V_TEST_PTR rbx, rcx
    jbe .int_fail
    mov rax, rbx
    V_TO_I64 rax
    cmp rax, r13
    jne .int_fail
    ; val_to_i64 and int_unwrap must agree.
    mov rdi, rbx
    call val_to_i64
    test edx, edx
    jnz .int_fail
    cmp rax, r13
    jne .int_fail
    mov rdi, rbx
    call int_unwrap
    cmp edx, INT_KIND_I64
    jne .int_fail
    cmp rdi, r13
    jne .int_fail
    jmp .int_next

.int_expect_boxed:
    ; Expect a heap PyIntObject: V_TEST_PTR=true, V_IS_INT=false, V_IS_FLOAT=false.
    V_TEST_PTR rbx, rcx
    ja .int_fail
    V_IS_INT rbx, rcx
    jae .int_fail
    V_IS_FLOAT rbx, rcx
    jb .int_fail
    mov rdi, rbx
    call int_to_i64
    cmp rax, r13
    jne .int_fail
    mov rdi, rbx
    call val_to_i64
    test edx, edx
    jnz .int_fail
    cmp rax, r13
    jne .int_fail
    mov rdi, rbx
    call int_unwrap
    cmp edx, INT_KIND_I64
    jne .int_fail
    cmp rdi, r13
    jne .int_fail
    mov rdi, rbx
    call obj_dealloc

.int_next:
    inc r12
    jmp .int_loop
.int_done:

    ; ---------------------------------------------------------------- group 2
    ; Floats: V_FROM_F64, V_IS_FLOAT, V_IS_INT, V_TEST_PTR, V_TO_F64, int_unwrap.
    xor r12, r12
.flt_loop:
    cmp r12, FLOAT_CASE_COUNT
    jae .flt_done

    mov rdx, r12
    shl rdx, 4                      ; 16 bytes per case
    lea rax, [rel float_cases]
    mov r13, [rax + rdx]            ; raw double bits
    mov r14, [rax + rdx + 8]        ; expected decoded bits

    ; The temporary form is always an immediate.
    mov rbx, r13
    V_FROM_F64_TMP rbx, rcx
    V_IS_FLOAT rbx, rcx
    jae .flt_fail
    V_TO_F64 rbx
    cmp rbx, r14
    jne .flt_fail

    mov rbx, r13
    V_FROM_F64 rbx, rcx             ; rbx = encoded Value
%ifndef FLOAT_STRESS
    movq xmm0, r13
    ucomisd xmm0, xmm0
    jnp .flt_imm
%endif
    ; A NaN: a float object of its own, with every bit kept.
    V_TEST_PTR rbx, rcx
    ja .flt_fail
    IS_OBJ_TYPE rbx, float_type
    jne .flt_fail
    cmp [rbx + PyFloatObject.value], r13
    jne .flt_fail
    mov rax, rbx
    V_FLOAT_BITS_OR rax, rcx, .flt_fail
    cmp rax, r13
    jne .flt_fail
    mov rdi, rbx
    call int_unwrap
    cmp edx, INT_KIND_NONE
    jne .flt_fail
    cmp rdi, rbx
    jne .flt_fail
    DECREF_V rbx, rcx
    inc r12
    jmp .flt_loop

.flt_imm:

    ; Must classify as float and neither pointer nor int immediate.
    V_IS_FLOAT rbx, rcx
    jae .flt_fail
    V_IS_INT rbx, rcx
    jae .flt_fail
    V_TEST_PTR rbx, rcx
    jbe .flt_fail

    ; Must decode to the bits that went in.
    mov rax, rbx
    V_TO_F64 rax
    cmp rax, r13
    jne .flt_fail

    ; int_unwrap must reject floats and preserve the Value in rdi.
    mov rdi, rbx
    call int_unwrap
    cmp edx, INT_KIND_NONE
    jne .flt_fail
    cmp rdi, rbx
    jne .flt_fail

    inc r12
    jmp .flt_loop
.flt_done:

    ; ---------------------------------------------------------------- group 3
    ; Pointer, NULL, and refcounting handling.
    xor r12, r12

    ; NULL: V_TEST_PTR=false, V_IS_INT=false, V_IS_FLOAT=false.
    xor eax, eax
    V_TEST_PTR rax, rcx
    jbe .ptr_fail
    V_IS_INT rax, rcx
    jae .ptr_fail
    V_IS_FLOAT rax, rcx
    jb .ptr_fail
    inc r12

    xor rax, rax
    DECREF_V rax, rcx               ; must be a no-op, not a NULL dereference
    XDECREF_V rax, rcx              ; must be a no-op
    inc r12

    ; A real object: V_TEST_PTR=true, INCREF_V / DECREF_V move refcount by one.
    lea rbx, [rel probe_obj]
    V_TEST_PTR rbx, rcx
    ja .ptr_fail
    V_IS_INT rbx, rcx
    jae .ptr_fail
    V_IS_FLOAT rbx, rcx
    jb .ptr_fail
    mov dword [rbx + PyObject.ob_ref_local], 7
    mov dword [rbx + PyObject.ob_ref_shared], 0
    mov eax, [gs:ThreadState.ts_tid]
    mov [rbx + PyObject.ob_tid], eax
    INCREF_V rbx, rcx
    cmp dword [rbx + PyObject.ob_ref_local], 8
    jne .ptr_fail
    inc r12
    DECREF_V rbx, rcx
    cmp dword [rbx + PyObject.ob_ref_local], 7
    jne .ptr_fail
    inc r12

    ; Immediates must never be refcounted.
    mov edi, 5
    call val_from_i64
    mov rbx, rax
    V_IS_INT rbx, rcx
    jb .ptr_fail
    INCREF_V rbx, rcx               ; must be a no-op
    DECREF_V rbx, rcx               ; must be a no-op
    mov rax, rbx
    V_TO_I64 rax
    cmp rax, 5
    jne .ptr_fail
    inc r12

    ; ---------------------------------------------------------------- group 4
    ; Native Value primitives: V_INT(n), V_PACK_I64 (immediate & boxed +
    ; register preservation), async sentinels (VH_SLEEP / VH_IOWAIT), and
    ; int_unwrap on bool / None singletons.
%define VT_WITNESS 0x5AFE0F1CE5AFE001

    ; Case 1: compile-time V_INT(42) and V_INT(-42)
    mov ebx, 1
    mov rax, V_INT(42)
    V_IS_INT rax, rcx
    jb .prim_fail
    V_TO_I64 rax
    cmp rax, 42
    jne .prim_fail
    mov rax, V_INT(-42)
    V_IS_INT rax, rcx
    jb .prim_fail
    V_TO_I64 rax
    cmp rax, -42
    jne .prim_fail

    ; Case 2: V_PACK_I64 in-range preserves witness registers
    mov ebx, 2
    mov r13, VT_WITNESS
    mov rdi, r13
    mov rsi, r13
    mov r14, 0x0003ffffffffffff     ; 2^50 - 1 (largest immediate for V_PACK_I64)
    mov r15, r14
    V_PACK_I64 r14, rcx
    cmp rdi, r13
    jne .prim_fail
    cmp rsi, r13
    jne .prim_fail
    V_IS_INT r14, rcx
    jb .prim_fail
    V_TO_I64 r14
    cmp r14, r15
    jne .prim_fail

    ; Case 3: V_PACK_I64 out-of-range boxes via val_from_i64_p and preserves
    ; caller-saved registers (rdi, rsi, r8, r9)
    mov ebx, 3
    mov r13, VT_WITNESS
    mov rdi, r13
    mov rsi, r13
    mov r8, r13
    mov r9, r13
    mov r14, 1 << 55
    V_PACK_I64 r14, rcx
    cmp rdi, r13
    jne .prim_fail
    cmp rsi, r13
    jne .prim_fail
    cmp r8, r13
    jne .prim_fail
    cmp r9, r13
    jne .prim_fail
    V_TEST_PTR r14, rcx
    ja .prim_fail
    mov rdi, r14
    call int_to_i64
    mov r15, 1 << 55
    cmp rax, r15
    jne .prim_fail
    mov rdi, r14
    call obj_dealloc

    ; Case 4: async SLEEP sentinel (VH_SLEEP + v_mask48), not ptr/int/float
    mov ebx, 4
    mov r13, 12345678901
    mov rax, r13
    or rax, [rel v_sleep_lo]
    V_TEST_PTR rax, rcx
    jbe .prim_fail
    V_IS_INT rax, rcx
    jae .prim_fail
    V_IS_FLOAT rax, rcx
    jb .prim_fail
    mov rdx, rax
    shr rdx, 48
    cmp edx, VH_SLEEP
    jne .prim_fail
    and rax, [rel v_mask48]
    cmp rax, r13
    jne .prim_fail

    ; Case 5: async IO_WAIT sentinel (VH_IOWAIT + v_mask48), not ptr/int/float
    mov ebx, 5
    mov r13, 0x0000000300000007
    mov rax, r13
    or rax, [rel v_iowait_lo]
    V_TEST_PTR rax, rcx
    jbe .prim_fail
    V_IS_INT rax, rcx
    jae .prim_fail
    V_IS_FLOAT rax, rcx
    jb .prim_fail
    mov rdx, rax
    shr rdx, 48
    cmp edx, VH_IOWAIT
    jne .prim_fail
    and rax, [rel v_mask48]
    cmp rax, r13
    jne .prim_fail

    ; Case 6: int_unwrap accepts bool_true -> (1, INT_KIND_I64) and rejects None
    mov ebx, 6
    lea rdi, [rel bool_true]
    call int_unwrap
    cmp edx, INT_KIND_I64
    jne .prim_fail
    cmp rdi, 1
    jne .prim_fail
    LOAD_NONE rdi
    mov r13, rdi
    call int_unwrap
    cmp edx, INT_KIND_NONE
    jne .prim_fail
    cmp rdi, r13
    jne .prim_fail

    ; ---------------------------------------------------------------- success
    xor eax, eax
    jmp .done

.int_fail:
    lea rax, [r12 + 1]
    add rax, 1000
    jmp .done
.flt_fail:
    lea rax, [r12 + 1]
    add rax, 2000
    jmp .done
.ptr_fail:
    lea rax, [r12 + 1]
    add rax, 3000
    jmp .done
.prim_fail:
    mov rax, rbx
    add rax, 4000

.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC value_selftest

;; ============================================================================
;; value_selftest_main() -> rax: process exit status
;;
;; Runs value_selftest and reports the outcome on stdout.
;; ============================================================================
DEF_FUNC value_selftest_main, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    call value_selftest
    mov rbx, rax
    test rbx, rbx
    jnz .fail

    mov edi, 1
    lea rsi, [rel msg_ok]
    mov edx, msg_ok_len
    call sys_write
    xor eax, eax
    pop rbx
    leave
    ret

.fail:
    mov edi, 1
    lea rsi, [rel msg_fail]
    mov edx, msg_fail_len
    call sys_write

    ; Render the case id as decimal into fail_buf, backwards from the end.
    lea rsi, [rel fail_buf + 31]
    mov byte [rsi], 10              ; trailing newline
    mov rax, rbx
    mov ecx, 10
.digits:
    xor edx, edx
    div rcx
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test rax, rax
    jnz .digits

    lea rdx, [rel fail_buf + 32]
    sub rdx, rsi                    ; length
    mov edi, 1
    call sys_write

    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC value_selftest_main

section .data
align 16
probe_obj:
    dd 1, 0, 1, 0   ; ob_ref_local=1, ob_ref_shared=0, ob_tid=1, ob_mutex=0
    dq 0            ; ob_type
