; value.inc - NaN-boxed 64-bit value representation ("Value")
;
; ==========================================================================
; ENCODING
; ==========================================================================
;
; A Value is ONE 64-bit word.  Let high16 = v >> 48.
;
;   high16            meaning                       decode
;   ----------------  ----------------------------  ------------------------
;   0x0000            PyObject*, RAW (v==0 => NULL) use as-is
;   0x0001 .. 0xFFF1  float64                       bits = v - V_F64_OFF
;   0xFFF2            async SLEEP sentinel          delay_ns = v & V_MASK48
;   0xFFF3            async IO_WAIT sentinel        fd|dir<<32 = v & V_MASK48
;   0xFFF4 .. 0xFFF7  reserved
;   0xFFF8 .. 0xFFFF  int immediate                 i = v - V_INT_BIAS
;
; Rationale:
;   * Linux x86-64 user virtual addresses are < 2^47, so every heap pointer
;     has high16 == 0.  Pointers are stored RAW: zero-cost dereference, and
;     NULL == 0 so `test reg, reg` still works as an error check.
;   * Non-NaN doubles span raw bits [0, 0xFFF0000000000000].  Adding 2^48
;     maps them to [0x0001000000000000, 0xFFF1000000000000], which collides
;     with neither pointer space nor tag space.
;   * A NaN is a heap PyFloatObject, never an immediate.  An immediate is
;     identified by its value, but two NaNs are different objects, and
;     `x in [x]` depends on it; a negative NaN would land in tag space as
;     well.  The object keeps the sign and the payload.
;   * Integers use a bias so that encode is one ADD and decode one SUB.
;     Immediate range is [-2^50, 2^50); anything wider becomes a heap
;     PyIntObject (Python ints are arbitrary precision anyway).
;
; None / True / False have NO immediate form: they are the immortal heap
; singletons none_singleton / bool_true / bool_false, stored as raw pointers.
;
; ==========================================================================

%ifndef VALUE_INC
%define VALUE_INC

%include "threadstate.inc"
%include "helgrind.inc"
%include "sync.inc"

; --- Encoding constants (assemble-time; see v_* symbols below for the
; --- runtime rip-relative copies, since x86-64 has no `cmp r64, imm64`.)
V_F64_OFF     equ 0x0001000000000000   ; float bias (2^48)
V_PTR_LIM     equ 0x0001000000000000   ; v < this  => pointer or NULL
V_PTR_MAX_M1  equ 0x0000FFFFFFFFFFFE   ; (v-1) <= this => non-NULL pointer
V_INF_X2      equ 0xFFE0000000000000   ; 2*bits above this => NaN, either sign
V_NAN_LIM     equ 0xFFF1000000000000   ; raw double bits >= this hit tag space
V_CANON_NAN   equ 0x7FF8000000000000   ; what V_FROM_F64_TMP makes of those
V_SLEEP_LO    equ 0xFFF2000000000000   ; async sleep sentinel base
V_IOWAIT_LO   equ 0xFFF3000000000000   ; async io-wait sentinel base
V_INT_LO          equ 0xFFF8000000000000   ; v >= this => int immediate
V_INT_BIAS        equ 0xFFFC000000000000   ; i = v - bias, range [-2^50, 2^50)
V_INT_INVERT_MASK equ 0x0007FFFFFFFFFFFF   ; ~V_INT_LO: v(~i) = v(i) ^ mask
V_MASK48          equ 0x0000FFFFFFFFFFFF
V_INT_SHIFT   equ 50                   ; log2 of the int immediate magnitude
V_NULL        equ 0

; high16 discriminators, for the `mov scratch, v / shr scratch, 48` form
VH_PTR        equ 0x0000
VH_F64_MAX    equ 0xFFF1
VH_SLEEP      equ 0xFFF2
VH_IOWAIT     equ 0xFFF3
VH_INT_LO     equ 0xFFF8

; Runtime constant pool, defined in src/val.asm.  A file that defines them
; sets VALUE_INC_NO_EXTERN before including this header.
%ifndef VALUE_INC_NO_EXTERN
extern v_f64_off
extern v_ptr_max_m1
extern v_inf_x2
extern v_nan_lim
extern v_canon_nan
extern v_int_lo
extern v_int_bias
extern v_int_invert_mask
extern v_mask48
extern v_sleep_lo
extern v_iowait_lo
extern val_from_i64
extern val_from_i64_p
extern val_box_f64_p
%endif

; Return-kind constants for int_unwrap(rdi = Value) -> (rdi, edx):
;   INT_KIND_NONE (0): not an integer; rdi is preserved as the original Value.
;   INT_KIND_I64  (1): flattened int64_t in rdi (immediate, bool, compact heap int,
;                      or int subclass wrapping one).
;   INT_KIND_GMP  (2): GMP-backed PyIntObject* in rdi (compact == 0).
INT_KIND_NONE equ 0
INT_KIND_I64  equ 1
INT_KIND_GMP  equ 2

; ==========================================================================
; CLASSIFICATION
; Each macro takes (value_reg, scratch_reg) and leaves flags set for the
; documented conditional jump.  Neither register may be the other.
; ==========================================================================

; CF=0 (jae) if v is an int immediate.
%macro V_IS_INT 2               ; %1 = value, %2 = scratch (clobbered)
    mov %2, %1
    shr %2, 48
    cmp %2, VH_INT_LO
%endmacro

; Branch to %3 unless the Value in %1 is an EXACT int: an immediate, or a heap
; object whose type is int_type itself (not bool, not a subclass).  Writes %2.
%macro V_EXACT_INT_OR 3
    V_IS_INT %1, %2
    jae %%ok
    V_TEST_PTR %1, %2
    ja %3
    lea %2, [rel int_type]
    cmp [%1 + PyObject.ob_type], %2
    jne %3
%%ok:
%endmacro

; CF=1 (jb) if v is a float immediate.
; (high16 - 1) < 0xFFF1 holds exactly for high16 in [0x0001, 0xFFF1];
; pointers wrap to 0xFFFFFFFFFFFFFFFF and correctly fail the test.
%macro V_IS_FLOAT 2             ; %1 = value, %2 = scratch (clobbered)
    mov %2, %1
    shr %2, 48
    dec %2
    cmp %2, VH_F64_MAX
%endmacro

; Test whether a Value is a real (non-NULL) pointer.  Use `ja` to branch away
; when it is NULL or an immediate, `jbe` when it is a pointer.
%macro V_TEST_PTR 2             ; %1 = value, %2 = scratch (clobbered)
    lea %2, [%1 - 1]
    cmp %2, [rel v_ptr_max_m1]
%endmacro

; ==========================================================================
; CONVERSION
; ==========================================================================

; Raw IEEE-754 double bits -> an OWNED Value.  A NaN becomes a new heap float,
; so the result has to be stored, returned or DECREF_V'd like any other
; reference.  Preserves every register but %1 and %2; never fails.
%macro V_FROM_F64 2             ; %1 = bits in/value out, %2 = scratch
%ifdef FLOAT_STRESS
    jmp %%box                   ; every float a heap float: see Makefile
%else
    lea %2, [%1 + %1]           ; shifts the sign out
    cmp %2, [rel v_inf_x2]
    ja %%box
    add %1, [rel v_f64_off]
%endif
%%done:
    COLD_BEGIN
%%box:
    push %1                     ; the bits in, the Value out
    call val_box_f64_p
    pop %1
    jmp %%done
    COLD_END
%endmacro

; The same for a Value that only lives as an argument to something that reads
; the number -- a repr, a hash, a comparison.  Owns nothing and never
; allocates, so a NaN has no identity here and a negative one loses its sign.
%macro V_FROM_F64_TMP 2         ; %1 = bits in/value out, %2 = scratch
    mov %2, [rel v_canon_nan]
    cmp %1, [rel v_nan_lim]
    cmovae %1, %2
    add %1, [rel v_f64_off]
%endmacro

; Value (known float IMMEDIATE) -> raw IEEE-754 double bits.
%macro V_TO_F64 1               ; %1 = value in / bits out
    sub %1, [rel v_f64_off]
%endmacro

; Value -> raw double bits, branching to %3 with %1 intact unless it is a
; float: an immediate, a heap NaN or an instance of a float subclass.  The
; EXACT form refuses the subclass.  Borrows the reference.
%macro V_FLOAT_BITS_OR 3        ; %1 = value in / bits out, %2 = scratch, %3 = label
    V_IS_FLOAT %1, %2
    jb %%imm
    V_TEST_PTR %1, %2
    ja %3
    mov %2, [%1 + PyObject.ob_type]
    test qword [%2 + PyTypeObject.tp_flags], TYPE_FLAG_FLOAT_SUBCLASS
    jz %3
    mov %1, [%1 + PyFloatObject.value]
    jmp %%done
%%imm:
    V_TO_F64 %1
%%done:
%endmacro

%macro V_EXACT_FLOAT_BITS_OR 3  ; %1 = value in / bits out, %2 = scratch, %3 = label
    V_IS_FLOAT %1, %2
    jb %%imm
    V_TEST_PTR %1, %2
    ja %3
    extern float_type
    lea %2, [rel float_type]
    cmp [%1 + PyObject.ob_type], %2
    jne %3
    mov %1, [%1 + PyFloatObject.value]
    jmp %%done
%%imm:
    V_TO_F64 %1
%%done:
%endmacro

; int64 -> Value, branching to %3 when the value does not fit the immediate
; range (the caller must then box it, e.g. via val_from_i64).
%macro V_FROM_I64 3             ; %1 = i64 in/value out, %2 = scratch, %3 = overflow label
    mov %2, %1
    sar %2, V_INT_SHIFT
    inc %2
    cmp %2, 2
    jae %3
    add %1, [rel v_int_bias]
%endmacro

; Value (known int immediate) -> int64.
%macro V_TO_I64 1               ; %1 = value in / int64 out
    sub %1, [rel v_int_bias]
%endmacro

; V_INT(n) -- the Value of a COMPILE-TIME integer constant, folded by NASM.
;
; An int immediate is just n + V_INT_BIAS, so a literal needs no runtime work
; at all: `mov rdx, V_INT(0)` is a single instruction instead of runtime boxing.
; Only for constants known to the assembler and inside the immediate range:
; NASM would fold a wider one into a FLOAT Value without a word, so
; `check_const_value` in src/compiler/lint.py is what refuses it -- a %define
; cannot check its own argument.
%define V_INT(n) ((n) + V_INT_BIAS)

; ==========================================================================
; VALUE / (PAYLOAD, TAG) CONVERSION SHIMS
;
; Bridge between single-word Value code and runtime functions that use the
; split (payload, tag) ABI.  The inline forms classify with a few compares
; and call out only for out-of-range integers.
; ==========================================================================

; int64 -> Value, boxing on overflow.  %2 must not be rax or rdi.
%macro V_PACK_I64 2             ; %1 = i64 in / Value out, %2 = scratch
%ifidni %2, rax
    %error "V_PACK_I64 scratch (%2) must not be rax"
%endif
%ifidni %2, rdi
    %error "V_PACK_I64 scratch (%2) must not be rdi"
%endif
    mov %2, %1
    sar %2, V_INT_SHIFT
    inc %2
    cmp %2, 2
    jae %%box
    add %1, [rel v_int_bias]
%%done:
    ; Outside the immediate range: box it, out of line so the common case
    ; falls through.  val_from_i64_p preserves every register except rax, so
    ; this cold path cannot disturb the caller.
    COLD_BEGIN
%%box:
    push rax
    push rdi
%ifnidni %1, rdi
    mov rdi, %1
%endif
    call val_from_i64_p
    mov %2, rax
    pop rdi
    pop rax
    mov %1, %2
    jmp %%done
    COLD_END
%endmacro

; ---------------------------------------------------------------------------
; Classify a Value that lives in memory, without first loading it into the
; register the caller is going to use.  Each writes only the scratch %2.
; ---------------------------------------------------------------------------

; Pointer test: follow with `ja` to branch away when NULL or an immediate.
%macro V_TEST_PTR_M 2           ; %1 = m64 holding a Value, %2 = scratch
    mov %2, %1
    dec %2
    cmp %2, [rel v_ptr_max_m1]
%endmacro

; Int-immediate test: follow with `jae` when it is one, `jb` when it is not.
%macro V_TEST_INT_M 2           ; %1 = m64 holding a Value, %2 = scratch
    mov %2, %1
    cmp %2, [rel v_int_lo]
%endmacro

; Float test: follow with `jbe` when it is one, `ja` when it is not.
%macro V_TEST_F64_M 2           ; %1 = m64 holding a Value, %2 = scratch
    mov %2, %1
    shr %2, 48
    dec %2
    cmp %2, VH_F64_MAX - 1
%endmacro

; ==========================================================================
; REFERENCE COUNTING
; A Value participates in refcounting iff it is a non-NULL pointer, i.e.
; 1 <= v < 2^48.  `lea scratch,[v-1]` + one unsigned compare tests both
; halves of that at once.
; ==========================================================================

;; --------------------------------------------------------------------------
;; The one biased-refcount state machine.  Every INCREF* / DECREF* form in
;; this file and in macros.inc is a wrapper that picks a ThreadState base
;; (`gs:` or pinned r15) and a set of RCF_* flags; nothing else open-codes
;; the owner / immortal / remote / sharded arms.
;;
;;   owner     ob_tid == ts_tid      plain inc/dec of ob_ref_local
;;   immortal  ob_tid == 0           nothing
;;   sharded   ob_tid == SHARDED     inc/dec this thread's shard slot
;;   remote    any other ob_tid      INC: lock add ob_ref_shared
;;                                   DEC: obj_decref_shared_p (preserves all)
;;
;; RCF_VALUE    %1 is any Value: skip unless it is a non-NULL pointer
;;              (`lea s,[v-1]` + one unsigned compare against v_ptr_max_m1).
;; RCF_SAVED    the wrapper pushed scratch %2 to borrow it; every path
;;              restores it before going on.  Preserves all GPRs on the
;;              owner-nonzero, immortal and sharded paths.
;; RCF_KEEPRDI  DEC: preserve rdi across the owner-zero dealloc call.
;; RCF_LEAF     DEC: publish disp_ip = [rbx - 2] into PyFrame (r12) before
;;              either cold call, for lazily-published leaf handlers.  Uses
;;              scratch, or r11 when RCF_SAVED (scratch is restored first).
;;
;; RCF_CONST    INC: the object is a code constant, so sample remote loads to
;;              find the contended ones (rc_share_const_p).  Needs r15.
;;
;; DEC's owner-zero path calls obj_decref_local_zero, which clobbers every
;; caller-saved register (rdi too, unless RCF_KEEPRDI).
;; --------------------------------------------------------------------------
%define RCF_VALUE   1
%define RCF_SAVED   2
%define RCF_KEEPRDI 4
%define RCF_LEAF    8
%define RCF_CONST   16

; disp_ip publication for RCF_LEAF (internal to _RC_DEC).
%macro _RC_LEAF_PUBLISH 2       ; %1 scratch, %2 RCF_*
%if (%2) & RCF_LEAF
%if (%2) & RCF_SAVED
    lea r11, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], r11
%else
    lea %1, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], %1
%endif
%endif
%endmacro

; COLD_BEGIN / COLD_END bracket code that runs rarely: it is laid down in
; .text.unlikely (declared by ASM_INIT; ld gathers every object's copy into
; one run ahead of .text), and COLD_END returns to the caller's section.
; Branch from the hot path into it with a jcc and jump back explicitly --
; nothing falls through across either boundary.
; The two do not nest: COLD_END returns to the section the FILE is in, not to
; an enclosing cold block, and a macro that opens its own cold block inside
; one would lay its hot and cold halves end to end.  __cold_open says so at
; assembly time.
%assign __cold_open 0
%macro COLD_BEGIN 0
%if __cold_open
    %error "COLD_BEGIN inside COLD_BEGIN: cold blocks do not nest"
%endif
%assign __cold_open 1
    [section .text.unlikely]
%endmacro

%macro COLD_END 0
%assign __cold_open 0
    __?SECT?__
%endmacro

; A remote load of a code constant: every RC_CONST_SAMPLE-th asks for the
; constant to be sharded.  Internal to _RC_INC; preserves all GPRs.
RC_CONST_SAMPLE equ 64
%macro _RC_SAMPLE_CONST 2       ; %1 object reg, %2 RCF_*
%if (%2) & RCF_CONST
    inc dword [r15 + ThreadState.ts_const_tick]
    test dword [r15 + ThreadState.ts_const_tick], RC_CONST_SAMPLE - 1
    jnz %%no
    push rdi
    push rdi                    ; twice: rsp stays 16-aligned
    mov rdi, %1
    extern rc_share_const_p
    call rc_share_const_p
    pop rdi
    pop rdi
%%no:
%endif
%endmacro

%ifndef NO_COLD_SPLIT
; Hot path: owner and immortal objects never leave the caller's code; the
; remote and sharded arms and the dealloc calls live in .text.unlikely.
%macro _RC_INC 5                ; %1 obj/value, %2 scratch, %3 ts_tid addr, %4 ts_sharded_rc base, %5 RCF_*
%if (%5) & RCF_VALUE
    lea %2, [%1 - 1]
    cmp %2, [rel v_ptr_max_m1]
    ja %%done
%endif
    mov _R32_%+%2, [%1 + PyObject.ob_tid]
    test _R32_%+%2, _R32_%+%2
    jz %%done                   ; immortal
    cmp _R32_%+%2, [%3]
    jne %%nonlocal
    inc dword [%1 + PyObject.ob_ref_local]
    COLD_BEGIN
%%nonlocal:
    cmp _R32_%+%2, REF_TID_SHARDED
    je %%sharded
    HG_DISABLE_CHECKING %1, 12
    lock add dword [%1 + PyObject.ob_ref_shared], REF_SHARED_ONE
    _RC_SAMPLE_CONST %1, %5
    jmp %%done
%%sharded:
    mov _R32_%+%2, [%1 + PyObject.ob_ref_local]
    inc dword [%4 + %2*4]
    jmp %%done
    COLD_END
%%done:
%endmacro

%macro _RC_DEC 5                ; %1 obj/value, %2 scratch, %3 ts_tid addr, %4 ts_sharded_rc base, %5 RCF_*
%ifidni %1, %2
    %error "refcount macro: object and scratch registers must differ"
%endif
%if (%5) & RCF_VALUE
    lea %2, [%1 - 1]
    cmp %2, [rel v_ptr_max_m1]
    ja %%skip
%endif
    mov _R32_%+%2, [%1 + PyObject.ob_tid]
    test _R32_%+%2, _R32_%+%2
%if (%5) & RCF_SAVED
    jz %%pop_skip               ; immortal
%else
    jz %%skip                   ; immortal
%endif
    cmp _R32_%+%2, [%3]
    jne %%nonlocal
%if (%5) & RCF_SAVED
    pop %2
%endif
    dec dword [%1 + PyObject.ob_ref_local]
    jz %%zero
    COLD_BEGIN
%%zero:
    _RC_LEAF_PUBLISH %2, %5
%if (%5) & RCF_KEEPRDI
    push rdi
    push rdi
%endif
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_local_zero
    call obj_decref_local_zero
%if (%5) & RCF_KEEPRDI
    pop rdi
    pop rdi
%endif
    jmp %%skip
%%nonlocal:
    cmp _R32_%+%2, REF_TID_SHARDED
    je %%sharded
%if (%5) & RCF_SAVED
    pop %2
%endif
    _RC_LEAF_PUBLISH %2, %5
    push rdi
    push rdi
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_shared_p
    call obj_decref_shared_p
    pop rdi
    pop rdi
    jmp %%skip
%%sharded:
    mov _R32_%+%2, [%1 + PyObject.ob_ref_local]
    dec dword [%4 + %2*4]
%if (%5) & RCF_SAVED
%%pop_skip:
    pop %2
%endif
    jmp %%skip
    COLD_END
%%skip:
%endmacro

%else ; NO_COLD_SPLIT: every arm inline, for A/B measurement
%macro _RC_INC 5                ; %1 obj/value, %2 scratch, %3 ts_tid addr, %4 ts_sharded_rc base, %5 RCF_*
%if (%5) & RCF_VALUE
    lea %2, [%1 - 1]
    cmp %2, [rel v_ptr_max_m1]
    ja %%done
%endif
    mov _R32_%+%2, [%1 + PyObject.ob_tid]
    cmp _R32_%+%2, [%3]
    jne %%nonlocal
    inc dword [%1 + PyObject.ob_ref_local]
    jmp %%done
%%nonlocal:
    test _R32_%+%2, _R32_%+%2
    jz %%done
    cmp _R32_%+%2, REF_TID_SHARDED
    je %%sharded
    HG_DISABLE_CHECKING %1, 12
    lock add dword [%1 + PyObject.ob_ref_shared], REF_SHARED_ONE
    _RC_SAMPLE_CONST %1, %5
    jmp %%done
%%sharded:
    mov _R32_%+%2, [%1 + PyObject.ob_ref_local]
    inc dword [%4 + %2*4]
%%done:
%endmacro

%macro _RC_DEC 5                ; %1 obj/value, %2 scratch, %3 ts_tid addr, %4 ts_sharded_rc base, %5 RCF_*
%ifidni %1, %2
    %error "refcount macro: object and scratch registers must differ"
%endif
%if (%5) & RCF_VALUE
    lea %2, [%1 - 1]
    cmp %2, [rel v_ptr_max_m1]
    ja %%skip
%endif
    mov _R32_%+%2, [%1 + PyObject.ob_tid]
    cmp _R32_%+%2, [%3]
    jne %%nonlocal
%if (%5) & RCF_SAVED
    pop %2
%endif
    dec dword [%1 + PyObject.ob_ref_local]
    jnz %%skip
    _RC_LEAF_PUBLISH %2, %5
%if (%5) & RCF_KEEPRDI
    push rdi
    push rdi
%endif
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_local_zero
    call obj_decref_local_zero
%if (%5) & RCF_KEEPRDI
    pop rdi
    pop rdi
%endif
    jmp %%skip
%%nonlocal:
    test _R32_%+%2, _R32_%+%2
%if (%5) & RCF_SAVED
    jz %%pop_skip
%else
    jz %%skip
%endif
    cmp _R32_%+%2, REF_TID_SHARDED
    je %%sharded
%if (%5) & RCF_SAVED
    pop %2
%endif
    _RC_LEAF_PUBLISH %2, %5
    push rdi
    push rdi
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_shared_p
    call obj_decref_shared_p
    pop rdi
    pop rdi
    jmp %%skip
%%sharded:
    mov _R32_%+%2, [%1 + PyObject.ob_ref_local]
    dec dword [%4 + %2*4]
%if (%5) & RCF_SAVED
%%pop_skip:
    pop %2
%endif
%%skip:
%endmacro
%endif ; NO_COLD_SPLIT

%macro INCREF_V 2               ; %1 = value, %2 = scratch (clobbered)
    _RC_INC %1, %2, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc, RCF_VALUE
%endmacro

; Handler-only form: reads ts_tid through pinned r15 (ThreadState*) instead of gs:.
%macro INCREF_V_VM 2            ; %1 = value, %2 = scratch (clobbered)
    _RC_INC %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc, RCF_VALUE
%endmacro

; INCREF_V_VM for a Value just read from co_consts.
%macro INCREF_CONST_VM 2        ; %1 = value, %2 = scratch (clobbered)
    _RC_INC %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc, RCF_VALUE | RCF_CONST
%endmacro

; VALUE_EQ_FAST elem, needle, scratch, equal_label, unequal_label
;
; The two questions about `==` that a Value can answer without calling
; anything, for the loops that scan a container comparing every element
; against one needle.  Falls THROUGH when neither applies, so the caller's
; general comparison follows immediately.
;
;   - identical Values are equal.  obj_richcompare_bool answers this in its
;     own first compare, but only after two INCREF_Vs, a frame and a call --
;     and over a container of small integers, where every element IS its
;     Value, that compare is the only thing it does.
;   - two int immediates that are not the same Value are NOT equal, the
;     encoding being one-to-one.  That is the other half: the misses, which
;     the identity arm cannot settle and which are every element of the
;     container when the answer is "not found".
;
; Anything else -- a bool, which is a heap singleton; a heap integer, which
; is outside the immediate range; a float; a class with its own __eq__ --
; falls through and is compared properly.
; Both operands are int immediates iff their top 13 bits are all 1, i.e.
; `(elem & needle) >= V_INT_LO` unsigned.
%macro VALUE_EQ_FAST 5          ; %1 elem, %2 needle, %3 scratch, %4 eq, %5 ne
    cmp %1, %2
    je %4
    mov %3, %1
    and %3, %2
    cmp %3, [rel v_int_lo]
    jae %5
%endmacro

%macro DECREF_V 2               ; %1 = value, %2 = scratch (clobbered)
    _RC_DEC %1, %2, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc, RCF_VALUE
%endmacro

; DECREF_V is already NULL-safe; XDECREF_V exists for call-site clarity.
%macro XDECREF_V 2              ; %1 = value, %2 = scratch (clobbered)
    _RC_DEC %1, %2, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc, RCF_VALUE
%endmacro

; Handler-only forms: read ts_tid through pinned r15 (ThreadState*) instead of gs:.
%macro DECREF_V_VM 2            ; %1 = value, %2 = scratch (clobbered)
    _RC_DEC %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc, RCF_VALUE
%endmacro

%macro XDECREF_V_VM 2           ; %1 = value, %2 = scratch (clobbered)
    _RC_DEC %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc, RCF_VALUE
%endmacro

; Leaf-handler form: same as DECREF_V_VM, plus publishes disp_ip = [rbx - 2] on
; the cold dealloc path so any __del__ finalizer sees the exact instruction
; offset under lazy publication.  Requires r12 = PyFrame* and rbx = ip + 2.
%macro DECREF_V_LEAF 2          ; %1 = value, %2 = scratch (clobbered)
    _RC_DEC %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc, RCF_VALUE | RCF_LEAF
%endmacro

%endif ; VALUE_INC
