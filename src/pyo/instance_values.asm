; pyo/instance_values.asm - the attributes of a plain instance, without a dict
;
; The __dict__ word of a plain instance is 0, a PyDictObject*, or the address
; of an InstValues block with INST_VALUES_TAG added: the attribute values and
; nothing else.  The names are kept once, in the InstKeys of the type.  Names
; are only ever added there, so an index stands for the same name for as long
; as the type lives, and the first `count` names of the type are the names of
; a block's values, in the order they were set.
;
; Anything else needs a real dict, and gets one in place of the block: a name
; set in another order than the type's, a deletion, vars(), `__class__ = ...`.
; LOAD_INST_DICT does it, so a reader that knows nothing of blocks is correct.
;
; Blocks are made and changed only while the process has one thread.  In a
; threaded process a block is only ever exchanged for a dict, under
; inst_values_lock; two threads never read one at once.

%include "macros.inc"
%include "object.inc"
%include "sync.inc"
%include "threadstate.inc"

extern ap_malloc
extern ap_realloc
extern ap_free
extern ap_memcmp
extern dict_new
extern dict_reserve
extern dict_set_steal_v
extern instance_clear
extern instance_dealloc
extern instance_traverse
extern obj_decref
extern rt_threaded
extern str_hash
extern str_intern
extern str_type
extern type_bump_version
extern type_lookup_cached

; Setting names in another order costs the block and its replacement.  Each
; time adds INST_MISS_COST to InstKeys.misses, each new block takes one off,
; and past INST_MISS_LIMIT instances of the type start out with a dict.
INST_MISS_COST  equ 4
INST_MISS_LIMIT equ 256

section .data
align 4
inst_values_lock: dd 0

section .text

;; ============================================================================
;; inst_keys_find(rdi = InstKeys*, rsi = an exact str) -> rax = index, or -1
;; ============================================================================
DEF_FUNC inst_keys_find, 8              ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov ecx, [rdi + InstKeys.count]
    xor eax, eax
.same_object:
    cmp eax, ecx
    jae .by_value
    cmp rsi, [rdi + InstKeys.names + rax*8]
    je .found
    inc eax
    jmp .same_object

.by_value:
    mov rbx, rdi
    mov r12, rsi
    cmp qword [r12 + PyStrObject.ob_hash], -1
    jne .have_hash
    mov rdi, r12
    call str_hash
.have_hash:
    xor r13d, r13d
.loop:
    cmp r13d, [rbx + InstKeys.count]
    jae .absent
    mov rdi, [rbx + InstKeys.names + r13*8]
    mov rax, [r12 + PyStrObject.ob_hash]
    cmp rax, [rdi + PyStrObject.ob_hash]
    jne .next
    mov rdx, [r12 + PyStrObject.ob_size]
    cmp rdx, [rdi + PyStrObject.ob_size]
    jne .next
    add rdi, PyStrObject.data
    lea rsi, [r12 + PyStrObject.data]
    call ap_memcmp
    test eax, eax
    jnz .next
    mov eax, r13d
    jmp .found
.next:
    inc r13d
    jmp .loop
.absent:
    mov rax, -1
.found:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC inst_keys_find

;; ============================================================================
;; inst_values_index(rdi = instance with a block, rsi = an exact str)
;;   -> rax = the index of that attribute's value in the block, or -1
;; ============================================================================
DEF_FUNC inst_values_index, 8           ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + PyInstanceObject.inst_dict]
    mov rdi, [rdi + PyObject.ob_type]
    mov rdi, [rdi + PyHeapType.ht_keys]
    call inst_keys_find
    test rax, rax
    js .out
    cmp eax, [rbx - INST_VALUES_TAG + InstValues.count]
    jb .out
    mov rax, -1                         ; another instance has it, not this one
.out:
    pop rbx
    leave
    ret
END_FUNC inst_values_index

;; ============================================================================
;; inst_keys_for(rdi = type) -> rax = its InstKeys*, or 0 when instances of the
;; type cannot have a block
;; ============================================================================
DEF_FUNC_LOCAL inst_keys_for, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test dword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .none
    mov rax, [rbx + PyHeapType.ht_keys]
    test rax, rax
    jnz .out
    IF_INST_NOT_PLAIN rbx, .none
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HAS_SLOTS
    jnz .none
    CMP_SYM qword [rbx + PyTypeObject.tp_dealloc], instance_dealloc
    jne .none
    CMP_SYM qword [rbx + PyTypeObject.tp_traverse], instance_traverse
    jne .none
    CMP_SYM qword [rbx + PyTypeObject.tp_clear], instance_clear
    jne .none
    mov edi, InstKeys_size
    call ap_malloc
    mov dword [rax + InstKeys.count], 0
    mov dword [rax + InstKeys.misses], 0
    mov [rbx + PyHeapType.ht_keys], rax
.out:
    pop rbx
    leave
    ret
.none:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC inst_keys_for

;; ============================================================================
;; inst_values_put(rdi = instance, rsi = index into the type's InstKeys,
;;                 rdx = value Value) -> eax = 1, or 0 when it needs a dict
;;
;; Takes the reference to the value when it answers 1.  The instance has a
;; block or nothing yet, and the process one thread.
;; ============================================================================
DEF_FUNC inst_values_put
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rax, [rbx + PyObject.ob_type]
    mov r14, [rax + PyHeapType.ht_keys]
    mov rax, [rbx + PyInstanceObject.inst_dict]
    test rax, rax
    jz .first
    mov ecx, [rax - INST_VALUES_TAG + InstValues.count]
    cmp r12, rcx
    ja .miss
    je .append
    lea rcx, [rax - INST_VALUES_TAG + InstValues.values + r12*8]
    mov rdi, [rcx]
    mov [rcx], r13
    DECREF_V rdi, rsi
    jmp .stored

.append:
    cmp ecx, [rax - INST_VALUES_TAG + InstValues.capacity]
    jb .room
    ; 1, 3, 7, 15, 31: the block fills a 16-byte size class.
    lea r14d, [rcx*2 + 1]
    lea rdi, [rax - INST_VALUES_TAG]
    lea esi, [InstValues.values + r14*8]
    call ap_realloc
    mov [rax + InstValues.capacity], r14d
    add rax, INST_VALUES_TAG
    mov [rbx + PyInstanceObject.inst_dict], rax
.room:
    mov [rax - INST_VALUES_TAG + InstValues.values + r12*8], r13
    inc dword [rax - INST_VALUES_TAG + InstValues.count]
.stored:
    mov eax, 1
    jmp .out

.first:
    test r12, r12
    jnz .miss
    mov eax, [r14 + InstKeys.misses]
    test eax, eax
    jz .new_block
    cmp eax, INST_MISS_LIMIT
    jae .refuse
    dec dword [r14 + InstKeys.misses]
.new_block:
    ; As many values as the type has names, which the next instance will
    ; very likely set too.
    mov r14d, [r14 + InstKeys.count]
    or r14d, 1
    lea edi, [InstValues.values + r14*8]
    call ap_malloc
    mov dword [rax + InstValues.count], 1
    mov [rax + InstValues.capacity], r14d
    mov [rax + InstValues.values], r13
    add rax, INST_VALUES_TAG
    mov [rbx + PyInstanceObject.inst_dict], rax
    jmp .stored

.miss:
    add dword [r14 + InstKeys.misses], INST_MISS_COST
.refuse:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC inst_values_put

;; ============================================================================
;; inst_values_set(rdi = instance, rsi = name, rdx = value Value)
;;   -> eax = 1, or 0 when it needs a dict
;;
;; setattr() for an instance that has a block or nothing yet, in a process
;; with one thread.  A name the type has not seen becomes its next one.
;; ============================================================================
IVS_OBJ   equ 8
IVS_VALUE equ 16
IVS_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC inst_values_set, IVS_FRAME
    push rbx
    push r12
    mov [rbp - IVS_OBJ], rdi
    mov [rbp - IVS_VALUE], rdx
    mov r12, rsi
    IS_OBJ_TYPE r12, str_type
    jne .no
    mov rdi, [rdi + PyObject.ob_type]
    call inst_keys_for
    test rax, rax
    jz .no
    mov rbx, rax
    mov rdi, rbx
    mov rsi, r12
    call inst_keys_find
    test rax, rax
    jns .put

    ; A new name goes after all the others, so the instance must have those.
    mov eax, [rbx + InstKeys.count]
    cmp eax, INST_KEYS_MAX
    jae .no
    mov rdx, [rbp - IVS_OBJ]
    mov rdx, [rdx + PyInstanceObject.inst_dict]
    xor ecx, ecx
    test rdx, rdx
    jz .have_count
    mov ecx, [rdx - INST_VALUES_TAG + InstValues.count]
.have_count:
    cmp eax, ecx
    jne .put                            ; refused there, and counted
    mov rdi, r12
    call str_intern
    mov r12, rax
    mov ecx, [rbx + InstKeys.count]
    mov [rbx + InstKeys.names + rcx*8], rax     ; the reference transfers
    inc dword [rbx + InstKeys.count]

    ; A method cache on a name the type defines takes "not among the type's
    ; InstKeys" to mean that no block can hide it (op_load_attr_method_with_values).
    mov rdi, [rbp - IVS_OBJ]
    mov rdi, [rdi + PyObject.ob_type]
    mov rsi, r12
    call type_lookup_cached
    test rax, rax
    jz .added
    DECREF_V rax, rcx
    mov rdi, [rbp - IVS_OBJ]
    mov rdi, [rdi + PyObject.ob_type]
    call type_bump_version
.added:
    mov eax, [rbx + InstKeys.count]
    dec eax
.put:
    mov rdi, [rbp - IVS_VALUE]
    INCREF_V rdi, rcx
    mov rdx, rdi
    mov rsi, rax
    mov rdi, [rbp - IVS_OBJ]
    call inst_values_put
    test eax, eax
    jnz .out
    mov rdi, [rbp - IVS_VALUE]
    DECREF_V rdi, rcx
.no:
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC inst_values_set

;; ============================================================================
;; inst_values_to_dict(rdi = instance) -> rax = its dict, borrowed, or 0
;;
;; Replace the block of an instance by a private dict with the same contents.
;; An instance without one, or no longer with one, keeps what it has.
;; ============================================================================
DEF_FUNC_LOCAL inst_values_to_dict
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    RT_LOCK_GATED inst_values_lock
    mov rax, [rbx + PyInstanceObject.inst_dict]
    test rax, INST_VALUES_TAG
    jz .out
    lea r12, [rax - INST_VALUES_TAG]
    call dict_new
    mov r13, rax
    or dword [r13 + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    dec qword [gs:ThreadState.ts_gen0_count]    ; part of the instance, until exposed
    mov rdi, r13
    mov esi, [r12 + InstValues.count]
    call dict_reserve
    xor r14d, r14d
.loop:
    cmp r14d, [r12 + InstValues.count]
    jae .filled
    mov rdi, r13
    mov rsi, [rbx + PyObject.ob_type]
    mov rsi, [rsi + PyHeapType.ht_keys]
    mov rsi, [rsi + InstKeys.names + r14*8]
    mov rdx, [r12 + InstValues.values + r14*8]
    call dict_set_steal_v               ; err: the keys are exact str, the dict private
    inc r14d
    jmp .loop
.filled:
    mov [rbx + PyInstanceObject.inst_dict], r13
    mov rdi, r12
    call ap_free
    mov rax, r13
.out:
    RT_UNLOCK_GATED inst_values_lock
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC inst_values_to_dict

;; ============================================================================
;; inst_values_to_dict_p([rsp] = instance) -> [rsp] = its dict, borrowed, or 0
;;
;; inst_values_to_dict for LOAD_INST_DICT, whose users count on every other
;; register and may have rsp at any multiple of 8.
;; ============================================================================
IVP_ARG   equ -16                        ; above the return address
IVP_XMM   equ 0                         ; offsets from the aligned rsp
IVP_GPR   equ 128
IVP_FRAME equ 208
DEF_FUNC inst_values_to_dict_p, IVP_FRAME
    and rsp, -16
    mov [rsp + IVP_GPR + 0], rax
    mov [rsp + IVP_GPR + 8], rcx
    mov [rsp + IVP_GPR + 16], rdx
    mov [rsp + IVP_GPR + 24], rsi
    mov [rsp + IVP_GPR + 32], rdi
    mov [rsp + IVP_GPR + 40], r8
    mov [rsp + IVP_GPR + 48], r9
    mov [rsp + IVP_GPR + 56], r10
    mov [rsp + IVP_GPR + 64], r11
%assign i 0
%rep 8
    movaps [rsp + IVP_XMM + i*16], xmm %+ i
%assign i i+1
%endrep
    mov rdi, [rbp - IVP_ARG]
    call inst_values_to_dict
    mov [rbp - IVP_ARG], rax
%assign i 0
%rep 8
    movaps xmm %+ i, [rsp + IVP_XMM + i*16]
%assign i i+1
%endrep
    mov rax, [rsp + IVP_GPR + 0]
    mov rcx, [rsp + IVP_GPR + 8]
    mov rdx, [rsp + IVP_GPR + 16]
    mov rsi, [rsp + IVP_GPR + 24]
    mov rdi, [rsp + IVP_GPR + 32]
    mov r8, [rsp + IVP_GPR + 40]
    mov r9, [rsp + IVP_GPR + 48]
    mov r10, [rsp + IVP_GPR + 56]
    mov r11, [rsp + IVP_GPR + 64]
    leave
    ret
END_FUNC inst_values_to_dict_p

;; ============================================================================
;; inst_values_free(rdi = a tagged InstValues*, no longer an instance's)
;;   -> nothing
;; Release the values and the block.
;; ============================================================================
DEF_FUNC inst_values_free
    push rbx
    push r12
    lea rbx, [rdi - INST_VALUES_TAG]
    xor r12d, r12d
.loop:
    cmp r12d, [rbx + InstValues.count]
    jae .done
    mov rdi, [rbx + InstValues.values + r12*8]
    DECREF_V rdi, rsi
    inc r12d
    jmp .loop
.done:
    mov rdi, rbx
    call ap_free
    pop r12
    pop rbx
    leave
    ret
END_FUNC inst_values_free

;; ============================================================================
;; inst_values_traverse(rdi = a tagged InstValues*, r14 = visit callback)
;;   -> nothing
;; ============================================================================
DEF_FUNC inst_values_traverse
    push rbx
    push r12
    lea rbx, [rdi - INST_VALUES_TAG]
    mov r12d, [rbx + InstValues.count]
    add rbx, InstValues.values
.loop:
    mov rdi, [rbx]                      ; a block holds one value at least
    VISIT_V rdi, rsi
    add rbx, 8
    dec r12d
    jnz .loop
    pop r12
    pop rbx
    leave
    ret
END_FUNC inst_values_traverse

;; ============================================================================
;; inst_keys_free(rdi = InstKeys* or 0) -> nothing
;; ============================================================================
DEF_FUNC inst_keys_free
    push rbx
    push r12
    test rdi, rdi
    jz .out
    mov rbx, rdi
    xor r12d, r12d
.loop:
    cmp r12d, [rbx + InstKeys.count]
    jae .done
    mov rdi, [rbx + InstKeys.names + r12*8]
    call obj_decref
    inc r12d
    jmp .loop
.done:
    mov rdi, rbx
    call ap_free
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC inst_keys_free
