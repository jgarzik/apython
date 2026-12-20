; val.asm - NaN-boxed Value helpers and runtime constant pool
;
; Defines the rip-relative constant pool declared by include/value.inc, plus
; integer boxing/unboxing helpers (`val_from_i64`, `val_from_i64_p`,
; `val_to_i64`).

%define VALUE_INC_NO_EXTERN
%include "macros.inc"
%include "object.inc"

extern int_new_compact
extern ap_malloc
extern float_type

;; ============================================================================
;; Runtime constant pool
;;
;; x86-64 has no `cmp r64, imm64`, so the encoding constants live here and are
;; referenced as `[rel v_*]` from the macros in include/value.inc.  They are
;; read on every hot classification, so they stay resident in L1.
;; ============================================================================
section .rodata
align 64
global v_f64_off
global v_ptr_max_m1
global v_inf_x2
global v_nan_lim
global v_canon_nan
global v_int_lo
global v_int_bias
global v_int_invert_mask
global v_mask48
global v_sleep_lo
global v_iowait_lo

v_f64_off:         dq V_F64_OFF
v_ptr_max_m1:      dq V_PTR_MAX_M1
v_inf_x2:          dq V_INF_X2
v_nan_lim:         dq V_NAN_LIM
v_canon_nan:       dq V_CANON_NAN
v_int_lo:          dq V_INT_LO
v_int_bias:        dq V_INT_BIAS
v_int_invert_mask: dq V_INT_INVERT_MASK
v_mask48:          dq V_MASK48
v_sleep_lo:        dq V_SLEEP_LO
v_iowait_lo:       dq V_IOWAIT_LO

section .text

;; ============================================================================
;; val_from_i64(rdi: int64) -> rax: Value
;; ABI: leaf
;;
;; Encode a signed 64-bit integer.  Values in [-2^50, 2^50) become immediates;
;; anything wider is boxed into a heap PyIntObject (owned reference).
;;
;; EVERY int64 -> Value conversion must go through this (or the V_FROM_I64
;; macro with an overflow branch) because immediate ints cover [-2^50, 2^50),
;; not the full int64 range.
;; ============================================================================
DEF_FUNC_BARE val_from_i64
%ifdef INT_STRESS_BOX
    ; Stress build (make INT_STRESS=1): box anything with |v| >= INT_STRESS_BOX
    ; as a compact heap int so the test suite exercises heap-int paths.
    mov rax, rdi
    mov rdx, rdi
    sar rdx, 63
    xor rax, rdx
    sub rax, rdx
    cmp rax, INT_STRESS_BOX
    jae .box
%endif
    mov rax, rdi
    V_FROM_I64 rax, rdx, .box
    ret
.box:
    jmp int_new_compact         ; rdi holds the int64; returns rax = PyIntObject* (Value)
END_FUNC val_from_i64

;; ============================================================================
;; val_from_i64_p(rdi: int64) -> rax: Value
;; ABI: preserve
;; Clobbers: rax
;;
;; As val_from_i64, but preserves every register except rax so the V_PACK_I64
;; macro can call it from anywhere without knowing what is live.
;; ============================================================================
VFI_PUSHED equ 64           ; rbp less the eight caller-saved pushes
DEF_FUNC val_from_i64_p
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    and rsp, -16                ; the callee may reach ap_malloc
    call val_from_i64           ; rdi already holds the value
    lea rsp, [rbp - VFI_PUSHED] ; undo the alignment, back to the eight pushes
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    leave
    ret
END_FUNC val_from_i64_p

;; ============================================================================
;; val_box_f64_p([rsp + 8] = double bits) -> [rsp + 8] = owned PyFloatObject*
;; ABI: preserve
;; Clobbers: none
;;
;; V_FROM_F64's cold path: a NaN as an object of its own.  The argument and
;; the result share the slot the macro pushes, so nothing else is touched, the
;; xmm registers included -- arithmetic around the macro keeps values there.
;; ============================================================================
VBF_SLOT   equ 16           ; [rbp + VBF_SLOT] = the caller's pushed slot
VBF_PUSHED equ 80           ; rbp less the frame and the nine pushes
VBF_XMM    equ 256
DEF_FUNC val_box_f64_p, 8           ; + 9 pushes = 80, 16-aligned
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    sub rsp, VBF_XMM
    and rsp, -16
%assign __vbf_i 0
%rep 16
    movaps [rsp + __vbf_i*16], xmm %+ __vbf_i
%assign __vbf_i __vbf_i + 1
%endrep
    mov edi, PyFloatObject_size
    call ap_malloc              ; never NULL
    INIT_OBJ_RC rax
    lea rcx, [rel float_type]
    mov [rax + PyObject.ob_type], rcx
    mov rcx, [rbp + VBF_SLOT]
    mov [rax + PyFloatObject.value], rcx
    mov [rbp + VBF_SLOT], rax
%assign __vbf_i 0
%rep 16
    movaps xmm %+ __vbf_i, [rsp + __vbf_i*16]
%assign __vbf_i __vbf_i + 1
%endrep
    lea rsp, [rbp - VBF_PUSHED]
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    leave
    ret
END_FUNC val_box_f64_p

;; ============================================================================
;; val_to_i64(rdi: Value) -> rax: int64, edx: 0 on success / 1 on failure
;;
;; Decode an integer Value (immediate or heap PyIntObject) to int64.
;; ============================================================================
extern int_to_i64
DEF_FUNC val_to_i64
    mov rax, rdi
    cmp rax, [rel v_int_lo]
    jb .heap
    V_TO_I64 rax
    xor edx, edx
    leave
    ret
.heap:
    ; Heap PyIntObject (or anything else the caller vouched for).
    call int_to_i64
    xor edx, edx
    leave
    ret
END_FUNC val_to_i64
