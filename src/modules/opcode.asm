; opcode.asm - native `_opcode` module (CPython Modules/_opcode.c + compile.c).
;
; Implements:
;   - `_opcode.stack_effect(opcode, oparg=None, /, *, jump=None) -> int`
;   - `_opcode.get_specialization_stats() -> None`
;
; Exact CPython 3.12 opcode table (opcodes 0..266 including pseudo-ops),
; jump-dependent effects, and all 18 oparg-dependent formulas.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern bool_false
extern bool_true
extern builtin_func_new
extern builtin_func_new_checked
extern dict_new
extern dict_set_str
extern exc_TypeError_type
extern exc_ValueError_type
extern math_bind_kw_named
extern module_new
extern none_singleton
extern obj_as_index
extern obj_decref
extern set_exception
extern str_from_cstr_heap

HAVE_ARGUMENT    equ 90
MIN_PSEUDO       equ 256
MAX_PSEUDO       equ 266
SE_INVALID       equ -128
SE_SPECIAL       equ -127
FVS_MASK         equ 0x03
FVS_HAVE_SPEC    equ 0x04

section .text

;; ============================================================================
;; opc_as_i64(rdi = Value) -> rax = i64, edx = 1 ok / 0 error
;; ============================================================================
DEF_FUNC_LOCAL opc_as_i64
    call obj_as_index                   ; err: checked via current_exception below
    cmp rax, -1
    jne .ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
.ok:
    mov edx, 1
    leave
    ret
.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC opc_as_i64

;; ============================================================================
;; opc_stack_effect_fn(rdi = args, rsi = nargs) -> int Value or 0
;; _opcode.stack_effect(opcode, oparg=None, /, *, jump=None)
;; ============================================================================
OSE_ARGS  equ 8
OSE_NPOS  equ 16
OSE_OPC   equ 24
OSE_OPARG equ 32
OSE_JUMP  equ 40                        ; -1 = None, 0 = False, 1 = True
OSE_KW0   equ 48                        ; jump (keyword-only)
OSE_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL opc_stack_effect_fn, OSE_FRAME
    mov [rbp - OSE_ARGS], rdi
    mov qword [rbp - OSE_KW0], 0
    lea rdx, [rel opc_se_kwnames]
    lea rcx, [rbp - OSE_KW0]
    lea r8, [rel opc_n_stack_effect]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 1
    jb .too_few
    cmp rax, 2
    ja .too_many
    mov [rbp - OSE_NPOS], rax

    ; Parse opcode (positional arg 0)
    mov r8, [rbp - OSE_ARGS]
    mov rdi, [r8]
    call opc_as_i64
    test edx, edx
    jz .fail
    mov [rbp - OSE_OPC], rax

    ; Compute has_arg(opcode):
    ;   ((op >= 90 && !(256 <= op <= 266)) || (260 <= op <= 266))
    xor ecx, ecx                        ; ecx = has_arg
    cmp rax, HAVE_ARGUMENT
    jl .ha_done
    cmp rax, MIN_PSEUDO
    jl .ha_yes
    cmp rax, MAX_PSEUDO
    jg .ha_yes
    cmp rax, 260
    jl .ha_done
.ha_yes:
    mov ecx, 1
.ha_done:

    ; Parse oparg (positional arg 1, default None)
    mov qword [rbp - OSE_OPARG], 0
    lea r9, [rel none_singleton]
    cmp qword [rbp - OSE_NPOS], 2
    jb .oparg_is_none
    mov r8, [rbp - OSE_ARGS]
    mov rdi, [r8 + 8]
    cmp rdi, r9
    je .oparg_is_none
    ; oparg was provided and is not None
    test ecx, ecx
    jz .unexpected_oparg
    call opc_as_i64
    test edx, edx
    jz .fail
    mov [rbp - OSE_OPARG], rax
    jmp .parse_jump
.oparg_is_none:
    test ecx, ecx
    jnz .missing_oparg

.parse_jump:
    mov qword [rbp - OSE_JUMP], -1
    mov rax, [rbp - OSE_KW0]
    test rax, rax
    jz .compute
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .compute
    lea rcx, [rel bool_true]
    cmp rax, rcx
    je .j_true
    lea rcx, [rel bool_false]
    cmp rax, rcx
    jne .bad_jump
    mov qword [rbp - OSE_JUMP], 0
    jmp .compute
.j_true:
    mov qword [rbp - OSE_JUMP], 1

.compute:
    mov rax, [rbp - OSE_OPC]
    test rax, rax
    js .invalid
    cmp rax, MAX_PSEUDO
    jg .invalid

    lea r8, [rel opc_effect_table]
    movsx rcx, byte [r8 + rax*2]        ; eff_nojump
    movsx rdx, byte [r8 + rax*2 + 1]    ; eff_jump
    cmp ecx, SE_INVALID
    je .invalid
    cmp ecx, SE_SPECIAL
    je .special

    ; Constant (possibly jump-dependent) opcode
    mov r9, [rbp - OSE_JUMP]
    test r9, r9
    jz .ret_nojump
    jg .ret_jump
    ; jump == None -> max(eff_nojump, eff_jump)
    cmp edx, ecx
    cmovg ecx, edx
.ret_nojump:
    movsxd rdi, ecx
    jmp .ret_int
.ret_jump:
    movsxd rdi, edx
    jmp .ret_int

.special:
    ; 18 oparg-dependent opcodes (none are jump-dependent)
    mov rcx, [rbp - OSE_OPARG]
    cmp eax, 92                         ; UNPACK_SEQUENCE: oparg - 1
    je .sp_unpack_seq
    cmp eax, 94                         ; UNPACK_EX: (oparg & 0xFF) + (oparg >> 8)
    je .sp_unpack_ex
    cmp eax, 102                        ; BUILD_TUPLE: 1 - oparg
    je .sp_1_minus_arg
    cmp eax, 103                        ; BUILD_LIST: 1 - oparg
    je .sp_1_minus_arg
    cmp eax, 104                        ; BUILD_SET: 1 - oparg
    je .sp_1_minus_arg
    cmp eax, 105                        ; BUILD_MAP: 1 - 2*oparg
    je .sp_build_map
    cmp eax, 106                        ; LOAD_ATTR: oparg & 1
    je .sp_load_attr
    cmp eax, 116                        ; LOAD_GLOBAL: 1 + (oparg & 1)
    je .sp_load_global
    cmp eax, 130                        ; RAISE_VARARGS: -oparg
    je .sp_neg_arg
    cmp eax, 132                        ; MAKE_FUNCTION: -popcount(oparg & 0x0F)
    je .sp_make_func
    cmp eax, 133                        ; BUILD_SLICE: (oparg == 3) ? -2 : -1
    je .sp_build_slice
    cmp eax, 141                        ; LOAD_SUPER_ATTR: (oparg & 1) - 2
    je .sp_load_super
    cmp eax, 142                        ; CALL_FUNCTION_EX: -2 - (oparg & 1)
    je .sp_call_ex
    cmp eax, 155                        ; FORMAT_VALUE: ((oparg & 4) == 4) ? -1 : 0
    je .sp_format_val
    cmp eax, 156                        ; BUILD_CONST_KEY_MAP: -oparg
    je .sp_neg_arg
    cmp eax, 157                        ; BUILD_STRING: 1 - oparg
    je .sp_1_minus_arg
    cmp eax, 171                        ; CALL: -1 - oparg
    je .sp_call
    cmp eax, 237                        ; INSTRUMENTED_LOAD_SUPER_ATTR: (oparg & 1) - 2
    je .sp_load_super
    jmp .invalid

.sp_unpack_seq:
    lea rdi, [rcx - 1]
    jmp .ret_int
.sp_unpack_ex:
    mov rax, rcx
    and eax, 0xFF
    sar rcx, 8
    lea rdi, [rax + rcx]
    jmp .ret_int
.sp_1_minus_arg:
    mov edi, 1
    sub rdi, rcx
    jmp .ret_int
.sp_build_map:
    mov edi, 1
    sub rdi, rcx
    sub rdi, rcx
    jmp .ret_int
.sp_load_attr:
    mov rdi, rcx
    and edi, 1
    jmp .ret_int
.sp_load_global:
    mov rdi, rcx
    and edi, 1
    inc rdi
    jmp .ret_int
.sp_neg_arg:
    mov rdi, rcx
    neg rdi
    jmp .ret_int
.sp_make_func:
    ; -((oparg&1) + ((oparg>>1)&1) + ((oparg>>2)&1) + ((oparg>>3)&1))
    and ecx, 0x0F
    xor edi, edi
    test ecx, 1
    jz .mf2
    dec rdi
.mf2:
    test ecx, 2
    jz .mf4
    dec rdi
.mf4:
    test ecx, 4
    jz .mf8
    dec rdi
.mf8:
    test ecx, 8
    jz .ret_int
    dec rdi
    jmp .ret_int
.sp_build_slice:
    mov rdi, -1
    cmp rcx, 3
    jne .ret_int
    mov rdi, -2
    jmp .ret_int
.sp_load_super:
    mov rdi, rcx
    and edi, 1
    sub rdi, 2
    jmp .ret_int
.sp_call_ex:
    mov rdi, -2
    test ecx, 1
    jz .ret_int
    dec rdi
    jmp .ret_int
.sp_format_val:
    xor edi, edi
    test ecx, FVS_HAVE_SPEC
    jz .ret_int
    mov rdi, -1
    jmp .ret_int
.sp_call:
    mov rdi, -1
    sub rdi, rcx

.ret_int:
    call val_from_i64
    leave
    ret

.too_few:
    FAIL exc_TypeError_type, "stack_effect expected at least 1 argument, got 0", .fail
.too_many:
    FAIL exc_TypeError_type, "stack_effect expected at most 2 arguments", .fail
.missing_oparg:
    FAIL exc_ValueError_type, "stack_effect: opcode requires oparg but oparg was not specified", .fail
.unexpected_oparg:
    FAIL exc_ValueError_type, "stack_effect: opcode does not permit oparg but oparg was specified", .fail
.bad_jump:
    FAIL exc_ValueError_type, "stack_effect: jump must be False, True or None", .fail
.invalid:
    FAIL exc_ValueError_type, "invalid opcode or oparg", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC opc_stack_effect_fn

;; ============================================================================
;; opc_stack_effect_raw(edi = opcode, esi = oparg) -> eax = stack effect delta
;;   (SE_INVALID = -128 on unknown/invalid opcode; jump = None -> max)
;; ============================================================================
global opc_stack_effect_raw
DEF_FUNC_BARE opc_stack_effect_raw
    test edi, edi
    js .osr_invalid
    cmp edi, MAX_PSEUDO
    jg .osr_invalid
    lea r8, [rel opc_effect_table]
    movsx eax, byte [r8 + rdi*2]        ; eff_nojump
    movsx edx, byte [r8 + rdi*2 + 1]    ; eff_jump
    cmp eax, SE_INVALID
    je .osr_invalid
    cmp eax, SE_SPECIAL
    je .osr_special
    cmp edx, eax
    cmovg eax, edx                      ; jump = None -> max(nojump, jump)
    ret

.osr_special:
    mov ecx, esi
    cmp edi, 92                         ; UNPACK_SEQUENCE: oparg - 1
    je .osr_unpack_seq
    cmp edi, 94                         ; UNPACK_EX: (oparg & 0xFF) + (oparg >> 8)
    je .osr_unpack_ex
    cmp edi, 102                        ; BUILD_TUPLE: 1 - oparg
    je .osr_1_minus
    cmp edi, 103                        ; BUILD_LIST: 1 - oparg
    je .osr_1_minus
    cmp edi, 104                        ; BUILD_SET: 1 - oparg
    je .osr_1_minus
    cmp edi, 105                        ; BUILD_MAP: 1 - 2*oparg
    je .osr_build_map
    cmp edi, 106                        ; LOAD_ATTR: oparg & 1
    je .osr_load_attr
    cmp edi, 116                        ; LOAD_GLOBAL: 1 + (oparg & 1)
    je .osr_load_global
    cmp edi, 130                        ; RAISE_VARARGS: -oparg
    je .osr_neg
    cmp edi, 132                        ; MAKE_FUNCTION: -popcount(oparg & 0x0F)
    je .osr_make_func
    cmp edi, 133                        ; BUILD_SLICE: (oparg == 3) ? -2 : -1
    je .osr_build_slice
    cmp edi, 141                        ; LOAD_SUPER_ATTR: (oparg & 1) - 2
    je .osr_load_super
    cmp edi, 142                        ; CALL_FUNCTION_EX: -2 - (oparg & 1)
    je .osr_call_ex
    cmp edi, 155                        ; FORMAT_VALUE: ((oparg & 4) == 4) ? -1 : 0
    je .osr_format_val
    cmp edi, 156                        ; BUILD_CONST_KEY_MAP: -oparg
    je .osr_neg
    cmp edi, 157                        ; BUILD_STRING: 1 - oparg
    je .osr_1_minus
    cmp edi, 171                        ; CALL: -1 - oparg
    je .osr_call
    cmp edi, 237                        ; INSTRUMENTED_LOAD_SUPER_ATTR
    je .osr_load_super
.osr_invalid:
    mov eax, SE_INVALID
    ret
.osr_unpack_seq:
    lea eax, [rcx - 1]
    ret
.osr_unpack_ex:
    mov eax, ecx
    and eax, 0xFF
    shr ecx, 8
    add eax, ecx
    ret
.osr_1_minus:
    mov eax, 1
    sub eax, ecx
    ret
.osr_build_map:
    mov eax, 1
    sub eax, ecx
    sub eax, ecx
    ret
.osr_load_attr:
    mov eax, ecx
    and eax, 1
    ret
.osr_load_global:
    mov eax, ecx
    and eax, 1
    inc eax
    ret
.osr_neg:
    mov eax, ecx
    neg eax
    ret
.osr_make_func:
    and ecx, 0x0F
    xor eax, eax
    test ecx, 1
    jz .osr_mf2
    dec eax
.osr_mf2:
    test ecx, 2
    jz .osr_mf4
    dec eax
.osr_mf4:
    test ecx, 4
    jz .osr_mf8
    dec eax
.osr_mf8:
    test ecx, 8
    jz .osr_ret
    dec eax
.osr_ret:
    ret
.osr_build_slice:
    mov eax, -1
    cmp ecx, 3
    jne .osr_ret
    mov eax, -2
    ret
.osr_load_super:
    mov eax, ecx
    and eax, 1
    sub eax, 2
    ret
.osr_call_ex:
    mov eax, -2
    test ecx, 1
    jz .osr_ret
    dec eax
    ret
.osr_format_val:
    xor eax, eax
    test ecx, FVS_HAVE_SPEC
    jz .osr_ret
    mov eax, -1
    ret
.osr_call:
    mov eax, -1
    sub eax, ecx
    ret
END_FUNC opc_stack_effect_raw

;; ============================================================================
;; opc_get_spec_stats_fn(rdi = args, rsi = nargs) -> None
;; _opcode.get_specialization_stats() -> None
;; ============================================================================
DEF_FUNC_LOCAL opc_get_spec_stats_fn
    NO_KEYWORDS_RET "get_specialization_stats() takes no keyword arguments", .fail
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC opc_get_spec_stats_fn

;; ============================================================================
;; opcode_module_create() -> PyModuleObject* (_opcode)
;; ============================================================================
OMC_KEY   equ 8
OMC_VAL   equ 16
OMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global opcode_module_create
DEF_FUNC opcode_module_create, OMC_FRAME
    push rbx
    push r12

    call dict_new
    mov r12, rax

    ; stack_effect
    lea rdi, [rel opc_stack_effect_fn]
    lea rsi, [rel opc_n_stack_effect]
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov [rbp - OMC_VAL], rax
    lea rdi, [rel opc_n_stack_effect]
    call str_from_cstr_heap
    mov [rbp - OMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - OMC_VAL]
    call dict_set_str
    mov rdi, [rbp - OMC_KEY]
    call obj_decref
    mov rdi, [rbp - OMC_VAL]
    call obj_decref

    ; get_specialization_stats
    lea rdi, [rel opc_get_spec_stats_fn]
    lea rsi, [rel opc_n_spec_stats]
    xor edx, edx
    xor ecx, ecx
    call builtin_func_new_checked
    mov [rbp - OMC_VAL], rax
    lea rdi, [rel opc_n_spec_stats]
    call str_from_cstr_heap
    mov [rbp - OMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - OMC_VAL]
    call dict_set_str
    mov rdi, [rbp - OMC_KEY]
    call obj_decref
    mov rdi, [rbp - OMC_VAL]
    call obj_decref

    lea rdi, [rel opc_n_module]
    call str_from_cstr_heap
    mov [rbp - OMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - OMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC opcode_module_create

section .rodata
opc_n_module:       db "_opcode", 0
opc_n_stack_effect: db "stack_effect", 0
opc_n_spec_stats:   db "get_specialization_stats", 0
opc_kw_jump:        db "jump", 0

align 8
opc_se_kwnames:
    dq opc_kw_jump, 0

; 267 pairs of signed bytes: (effect_when_jump_false, effect_when_jump_true).
; -128 = invalid/specialized opcode, -127 = oparg-dependent formula above.
opc_effect_table:
    db 0,0, -1,-1, 1,1, -1,-1, -2,-2, -1,-1, -128,-128, -128,-128           ; 0..7
    db -128,-128, 0,0, -128,-128, 0,0, 0,0, -128,-128, -128,-128, 0,0       ; 8..15
    db -128,-128, 0,0, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 16..23
    db -128,-128, -1,-1, -2,-2, -4,-4, -128,-128, -128,-128, 1,1, 1,1       ; 24..31
    db 1,1, 1,1, -128,-128, 1,1, 0,0, 0,0, -128,-128, -128,-128             ; 32..39
    db -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 40..47
    db -128,-128, 1,1, 0,0, 1,1, 1,1, 1,1, -2,-2, -1,-1                     ; 48..55
    db -128,-128, -128,-128, -128,-128, -128,-128, -3,-3, -2,-2, -128,-128, -128,-128 ; 56..63
    db -128,-128, -128,-128, -128,-128, -128,-128, 0,0, 0,0, -128,-128, 1,1 ; 64..71
    db -128,-128, -128,-128, 1,1, 0,0, -128,-128, -128,-128, -128,-128, -128,-128 ; 72..79
    db -128,-128, -128,-128, -128,-128, -1,-1, -128,-128, 0,0, -128,-128, 1,1 ; 80..87
    db -128,-128, -1,-1, -1,-1, 0,0, -127,-127, 1,1, -127,-127, -2,-2       ; 88..95
    db -1,-1, -1,-1, 0,0, 0,0, 1,1, 1,1, -127,-127, -127,-127               ; 96..103
    db -127,-127, -127,-127, -127,-127, -1,-1, -1,-1, 1,1, 0,0, -128,-128   ; 104..111
    db -128,-128, -128,-128, -1,-1, -1,-1, -127,-127, -1,-1, -1,-1, -1,-1   ; 112..119
    db 1,1, 0,0, -1,-1, 0,0, 1,1, -1,-1, 0,0, 1,1                           ; 120..127
    db -1,-1, -1,-1, -127,-127, 0,0, -127,-127, -127,-127, 0,0, 0,0         ; 128..135
    db 1,1, 1,1, -1,-1, 0,0, 0,0, -127,-127, -127,-127, 1,1                 ; 136..143
    db 0,0, -1,-1, -1,-1, -2,-2, -128,-128, 0,0, 0,0, 0,0                   ; 144..151
    db -2,-2, -128,-128, -128,-128, -127,-127, -127,-127, -127,-127, -128,-128, -128,-128 ; 152..159
    db -128,-128, -128,-128, -1,-1, -1,-1, -1,-1, -1,-1, -128,-128, -128,-128 ; 160..167
    db -128,-128, -128,-128, -128,-128, -127,-127, 0,0, 0,0, -1,-1, 0,0     ; 168..175
    db 0,0, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 176..183
    db -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 184..191
    db -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 192..199
    db -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 200..207
    db -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 208..215
    db -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 216..223
    db -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -128,-128 ; 224..231
    db -128,-128, -128,-128, -128,-128, -128,-128, -128,-128, -127,-127, 0,0, 0,0 ; 232..239
    db 0,0, 0,0, -1,-1, 0,0, 0,0, 0,0, 0,0, 0,0                             ; 240..247
    db 0,0, 0,0, 0,0, -2,-2, -1,-1, 0,0, -128,-128, -128,-128               ; 248..255
    ; Pseudo-ops 256..266: SETUP_FINALLY, SETUP_CLEANUP, SETUP_WITH, POP_BLOCK,
    ; JUMP, JUMP_NO_INTERRUPT, LOAD_METHOD, LOAD_SUPER_METHOD,
    ; LOAD_ZERO_SUPER_METHOD, LOAD_ZERO_SUPER_ATTR, STORE_FAST_MAYBE_NULL
    db 0,1, 0,2, 0,1, 0,0, 0,0, 0,0, 1,1, -1,-1                             ; 256..263
    db -1,-1, -1,-1, -1,-1                                                  ; 264..266
