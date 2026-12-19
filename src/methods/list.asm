; methods/list.asm - list and tuple methods
;
; Methods are registered into each type's tp_dict by methods_init, in
; methods_init.asm.  A method is name(PyObject *self, PyObject **args,
; int64_t nargs); args are borrowed, the result is a new reference.

%include "macros.inc"
%include "object.inc"
%include "listsort.inc"
extern str_type
extern str_char_table
extern obj_as_index
extern obj_as_slice_index
%include "opcodes.inc"

; External functions
extern get_iterator_opt
extern ap_malloc
extern ap_free
extern list_clear
extern list_grow_items
extern ap_memmove
extern ap_strcmp
extern obj_decref
extern list_append_steal
extern list_append_slow
extern list_type
extern tuple_type
extern bool_true
extern bool_false
extern obj_richcompare_bool
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_IndexError_type
extern set_list_sorting_error
extern list_reverse_values

; Set entry layout constants (must match set.asm)

; --- moved to a sibling file by the split ---

section .text

;; ############################################################################
;;                         LIST METHODS
;; ############################################################################

;; ============================================================================
;; list_method_append(rdi = args, rsi = nargs) -> rax = None
;; ABI: leaf
;; Fails: 0
;; args[0]=self, args[1]=item.  Fast path appends inline without a frame;
;; growth and sorting errors tail-jump to list_method_append_slow.
;; ============================================================================
DEF_FUNC_BARE list_method_append
    mov rdx, [rdi]          ; self (list)
    mov rsi, [rdi + ARG1]      ; item Value (args[1])
    OBJ_LOCK rdx
    mov rcx, [rdx + PyListObject.ob_item]
    test rcx, rcx
    jz .lma_slow
    mov rax, [rdx + PyListObject.ob_size]
    cmp rax, [rdx + PyListObject.allocated]
    jge .lma_slow
    INCREF_V rsi, r8
    mov [rcx + rax * 8], rsi
    inc rax
    mov [rdx + PyListObject.ob_size], rax
    OBJ_UNLOCK rdx
    RET_NONE
    ret
.lma_slow:
    mov rdi, rdx
    jmp list_method_append_slow
END_FUNC list_method_append

;; ============================================================================
;; list_method_append_slow(rdi = list, rsi = item Value) -> rax = None
;; Fails: 0
;; Cold path for list_method_append (entered with OBJ_LOCK rdi HELD).
;; ============================================================================
DEF_FUNC_LOCAL list_method_append_slow
    xor edx, edx            ; steal = 0
    call list_append_slow
    ERR_M1 .lmas_fail
    RET_NONE
    leave
    ret
.lmas_fail:
    RET_NULL
    leave
    ret
END_FUNC list_method_append_slow

;; ============================================================================
;; list_method_pop(args, nargs) -> removed item
;; args[0]=self, optionally args[1]=index (default: last)
;; Fails: 0
;; ============================================================================
DEF_FUNC list_method_pop, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    mov rax, rdi            ; rax = args ptr
    mov rbx, [rax]          ; self (list)
    mov r12, rsi            ; nargs

    ; Get index (compute __index__ UNLOCKED before taking OBJ_LOCK)
    cmp r12, 2
    jge .pop_idx
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .pop_unlock_sorting
    mov r13, [rbx + PyListObject.ob_size]
    dec r13                 ; index = size - 1
    jmp .pop_do_locked

.pop_idx:
    mov rdi, [rax + ARG1]    ; args[1]
    V_IS_INT rdi, rcx
    jb .pop_idx_slow
    mov r13, rdi
    V_TO_I64 r13
    jmp .pop_idx_have
.pop_idx_slow:
    call obj_as_index
    ERR_M1 .pop_fail
    mov r13, rax
.pop_idx_have:

    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .pop_unlock_sorting
    test r13, r13
    jns .pop_do_locked
    add r13, [rbx + PyListObject.ob_size]

.pop_do_locked:
    ; Bounds check under OBJ_LOCK
    test r13, r13
    jl .pop_unlock_error
    cmp r13, [rbx + PyListObject.ob_size]
    jge .pop_unlock_error

    ; Take item (ownership transfers to caller)
    mov rax, [rbx + PyListObject.ob_item]
    mov r12, [rax + r13 * 8]

    ; Shift payloads down
    lea rdi, [rax + r13 * 8]
    lea rsi, [rdi + 8]
    mov rdx, [rbx + PyListObject.ob_size]
    sub rdx, r13
    dec rdx
    shl rdx, 3
    jz .pop_shrink
    call ap_memmove

.pop_shrink:
    dec qword [rbx + PyListObject.ob_size]
    OBJ_UNLOCK rbx

    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret

.pop_unlock_error:
    OBJ_UNLOCK rbx
.pop_error:
    SET_EXC exc_IndexError_type, "pop index out of range"
    jmp .pop_fail
.pop_unlock_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK rbx
.pop_sorting:
    call set_list_sorting_error
.pop_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_method_pop

;; ============================================================================
;; list_method_insert(args, nargs) -> None
;; args[0]=self, args[1]=index, args[2]=item
;; Fails: 0
;; ============================================================================
DEF_FUNC list_method_insert
    push rbx
    push r12
    push r13
    push r14

    mov rax, rdi            ; args (16-byte stride)
    mov rbx, [rax]          ; self = args[0]
    ; Check if list is being sorted (ob_item == NULL)
    cmp qword [rbx + PyListObject.ob_item], 0
    je .ins_sorting
    ; Get index (SmallInt fast path avoids obj_as_index call)
    mov rdi, [rax + ARG1]     ; args[1] Value
    V_IS_INT rdi, rcx
    jb .ins_idx_slow
    mov r12, rdi
    V_TO_I64 r12
    mov r13, [rax + ARG2]    ; item = args[2] Value
    jmp .ins_have_idx
.ins_idx_slow:
    push rax
    sub rsp, 8              ; 16-byte align across obj_as_index
    call obj_as_index       ; an index, so __index__ counts and a str does not
    ERR_M1 .ins_fail_pop
    mov r12, rax            ; index
    add rsp, 8
    pop rax
    mov r13, [rax + 16]     ; item = args[2] Value
.ins_have_idx:

    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .ins_unlock_sorting
    ; Clamp index to [0, size]
    test r12, r12
    jns .ins_pos
    add r12, [rbx + PyListObject.ob_size]
    test r12, r12
    jns .ins_pos
    xor r12d, r12d
.ins_pos:
    cmp r12, [rbx + PyListObject.ob_size]
    jle .ins_ok
    mov r12, [rbx + PyListObject.ob_size]
.ins_ok:

    mov rax, [rbx + PyListObject.ob_size]
    cmp rax, [rbx + PyListObject.allocated]
    jl .ins_no_grow
    mov rsi, [rbx + PyListObject.allocated]
    shl rsi, 1
    mov rdi, rbx
    call list_grow_items
.ins_no_grow:

    mov rax, [rbx + PyListObject.ob_item]
    mov rcx, r12
    shl rcx, 3
    lea rsi, [rax + rcx]
    lea rdi, [rsi + 8]
    mov rdx, [rbx + PyListObject.ob_size]
    sub rdx, r12
    shl rdx, 3
    jz .ins_place
    call ap_memmove

.ins_place:
    mov rax, [rbx + PyListObject.ob_item]
    INCREF_V r13, r14
    mov [rax + r12 * 8], r13
    inc qword [rbx + PyListObject.ob_size]
    OBJ_UNLOCK rbx

    RET_NONE
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ins_unlock_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK rbx
.ins_sorting:
    call set_list_sorting_error
    jmp .ins_fail
.ins_fail_pop:
    add rsp, 16                 ; align pad + saved args pointer
.ins_fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_method_insert

;; ============================================================================
;; list_method_reverse(args, nargs) -> None
;; args[0]=self, reverse in place
;; Fails: 0
;; ============================================================================
DEF_FUNC list_method_reverse, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]          ; self
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .rev_sorting
    mov rsi, [rbx + PyListObject.ob_size]
    mov rdi, [rbx + PyListObject.ob_item]
    call list_reverse_values
    OBJ_UNLOCK rbx
.rev_done:
    RET_NONE
    pop rbx
    leave
    ret
.rev_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK rbx
    call set_list_sorting_error
    pop rbx
    leave
    ret
END_FUNC list_method_reverse

;; ============================================================================
;; list_method_sort(args, nargs) -> None
;;
;; Everything AROUND the sort: the arity check, the two keywords, the key
;; array, emptying the list so that a re-entrant mutation is caught, and
;; putting it back.  The sort itself is timsort, in methods/list_sort.asm.
;;
;; What is sorted is the list's OWN ob_item array, in place, one Value per
;; element.  There is no conversion pass and no fat buffer: the previous
;; version allocated n x 16 bytes, V_UNPACKed every element into it, merged
;; sixteen-byte elements and packed the result back, which is the largest
;; single piece of (payload, tag) scaffolding that was left in the tree.
;;
;; With key=, the keys are a second array of the same length and the items
;; ride along as `values` -- CPython's sortslice, and the same reason for it:
;; the comparator only ever looks at a key, so a decorate-sort-undecorate
;; costs nothing at compare time.
;;
;; reverse= is TWO reversals, before and after, not a flag the inner loop
;; tests.  That is CPython's choice as well, and it is what keeps a stable
;; sort stable: reversing the input and the output leaves equal elements in
;; their original relative order, while flipping the comparison would not.
;; It also takes a compare out of every one of n log n comparisons.
;;
;; args[0] = self.
;; ============================================================================
LS_LIST    equ 8      ; the list
LS_N       equ 16     ; ob_size, taken before the list is emptied
LS_ITEMS   equ 24     ; the ob_item array, taken with it
LS_ALLOC   equ 32     ; and its capacity
LS_KEYS    equ 40     ; what is compared: LS_ITEMS, or the key array
LS_VALUES  equ 48     ; what rides along: 0, or LS_ITEMS
LS_KEY     equ 56     ; the key callable, or 0
LS_REV     equ 64     ; reverse=
LS_EXC     equ 72     ; current_exception on entry
LS_NK      equ 80     ; keys computed so far; the error path DECREFs them
;; list_method_sort(rdi = args, rsi = nargs) -> rax = None Value, or 0 on error
;; The MergeState sits at the top of the frame, so that adding a scalar slot
;; above cannot silently overlap it.
;; Fails: 0
LS_MS      equ 88 + MS_SIZE
LS_FRAME   equ LS_MS  ; + 5 pushes = 16-aligned
extern list_timsort
extern obj_call_n
extern obj_is_true
DEF_FUNC list_method_sort, LS_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    ; Save and clear current_exception across the sort so an active `except`
    ; block's handled exception is not mistaken for a sort failure.
    DUNDER_EXC_SAVE [rbp - LS_EXC]

    ; Consume kw_names_pending immediately so obj_is_true(reverse=) or an
    ; early error cannot leak it to nested calls.
    mov r13, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0

    ; sort() takes no positional argument beyond self; only the keywords key
    ; and reverse.  Check here rather than in add_method_to_dict_checked, which
    ; counts keyword values in nargs and
    ; would therefore reject l.sort(key=f).
    mov rax, rsi                ; nargs, self included
    test r13, r13
    jz .ls_have_npos
    sub rax, [r13 + PyTupleObject.ob_size]
.ls_have_npos:
    cmp rax, 1
    jg .ls_too_many

    mov rbx, [rdi]              ; self (list)
    mov r12, [rbx + PyListObject.ob_size]
    mov [rbp - LS_LIST], rbx
    mov [rbp - LS_N], r12
    mov qword [rbp - LS_REV], 0
    mov qword [rbp - LS_KEY], 0
    mov qword [rbp - LS_KEYS], 0
    mov qword [rbp - LS_VALUES], 0
    mov qword [rbp - LS_NK], 0

    ; --- Parse keyword arguments ---
    mov rax, r13
    test rax, rax
    jz .ls_no_kw

    push rdi                       ; save args ptr
    push rsi                       ; save nargs

    mov rcx, [rax + PyTupleObject.ob_size]  ; n_kw
    mov r8, rsi
    sub r8, rcx                    ; r8 = n_pos
    xor r9d, r9d                   ; kw index

.ls_kw_loop:
    cmp r9, rcx
    jge .ls_kw_done

    ; Get kwarg name string ptr from kw_names tuple
    mov r10, r9
    mov rbx, [rax + PyTupleObject.ob_item]
    mov r10, [rbx + r10 * 8]

    ; Kwarg value offset: (n_pos + kw_idx) * 8
    mov r11, r8
    add r11, r9
    shl r11, 3

    ; --- Check "reverse" ---
    push rax
    push rcx
    push r8
    push r9
    push r11
    push rdi
    lea rdi, [r10 + PyStrObject.data]
    CSTRING rsi, "reverse"
    call ap_strcmp
    mov r10d, eax
    pop rdi
    pop r11
    pop r9
    pop r8
    pop rcx
    pop rax
    test r10d, r10d
    jnz .ls_kw_not_reverse

    ; reverse= accepts any object, evaluated for truthiness via obj_is_true
    ; rather than checking only for exact bool_true.
    push rax
    push rcx
    push r8
    push r9
    push r11
    push rdi
    mov rdi, [rdi + r11]
    call obj_is_true            ; err: tested as r10 below, once the registers are back
    mov r10, rax
    pop rdi
    pop r11
    pop r9
    pop r8
    pop rcx
    pop rax
    cmp r10, -1                 ; never an answer: __bool__ raised
    je .ls_kw_raised
    mov [rbp - LS_REV], r10
    jmp .ls_kw_next

.ls_kw_not_reverse:
    ; --- Check "key" ---
    ; r10 was clobbered by strcmp result above, reload kwarg name
    mov r10, r9
    mov rbx, [rax + PyTupleObject.ob_item]
    mov r10, [rbx + r10 * 8]
    push rax
    push rcx
    push r8
    push r9
    push r11
    push rdi
    lea rdi, [r10 + PyStrObject.data]
    CSTRING rsi, "key"
    call ap_strcmp
    mov r10d, eax
    pop rdi
    pop r11
    pop r9
    pop r8
    pop rcx
    pop rax
    test r10d, r10d
    jnz .ls_kw_bad                 ; neither "reverse" nor "key"

    ; Extract key function value
    mov r10, [rdi + r11]           ; the key Value (a callable, so a pointer)
    ; key=None means no key function
    LOAD_NONE r14
    cmp r10, r14
    je .ls_kw_next
    mov [rbp - LS_KEY], r10

.ls_kw_next:
    inc r9
    jmp .ls_kw_loop

.ls_kw_done:
    pop rsi
    pop rdi
    mov rbx, [rbp - LS_LIST]       ; reload list (clobbered by kw parsing)

.ls_no_kw:
    ; Atomically detach ob_item under OBJ_LOCK (catches concurrent sort too)
    OBJ_LOCK rbx
    mov rax, [rbx + PyListObject.ob_item]
    test rax, rax
    jz .ls_unlock_sorting
    mov r12, [rbx + PyListObject.ob_size]
    mov [rbp - LS_N], r12
    cmp r12, 2
    jb .ls_trivial_locked

    mov [rbp - LS_ITEMS], rax
    mov [rbp - LS_KEYS], rax       ; with no key=, the items ARE the keys
    mov rax, [rbx + PyListObject.allocated]
    mov [rbp - LS_ALLOC], rax
    mov qword [rbx + PyListObject.ob_item], 0
    mov qword [rbx + PyListObject.ob_size], 0
    mov qword [rbx + PyListObject.allocated], -1
    OBJ_UNLOCK rbx

    cmp qword [rbp - LS_KEY], 0
    jz .ls_keys_ready

    ; --- key=: a parallel array, computed before anything is compared ----
    mov rdi, r12
    shl rdi, 3
    call ap_malloc
    mov [rbp - LS_KEYS], rax
    mov rax, [rbp - LS_ITEMS]
    mov [rbp - LS_VALUES], rax     ; the items now ride along with their keys
    xor r15d, r15d
.ls_keys_loop:
    cmp r15, [rbp - LS_N]
    jae .ls_keys_ready
    mov rax, [rbp - LS_ITEMS]
    mov rdi, [rax + r15*8]
    sub rsp, 16                    ; one Value; 16 keeps rsp aligned
    mov [rsp], rdi                 ; args[0] = item
    ; Call the key through obj_call_n: it handles functions, builtins, types
    ; and callable instances, and rejects non-callables (including immediate
    ; values or types without tp_call) with a proper TypeError.
    mov rdi, [rbp - LS_KEY]
    mov rsi, rsp                   ; args ptr -> &[item]
    mov edx, 1                     ; nargs = 1
    call obj_call_n
    add rsp, 16
    ERR_NULL .ls_failed
    mov rcx, [rbp - LS_KEYS]
    mov [rcx + r15*8], rax
    inc r15
    mov [rbp - LS_NK], r15
    jmp .ls_keys_loop

.ls_keys_ready:
    ; --- reverse=, half of it -------------------------------------------
    cmp qword [rbp - LS_REV], 0
    jz .ls_run
    mov rdi, [rbp - LS_KEYS]
    mov rsi, [rbp - LS_N]
    call ls_reverse_array
    cmp qword [rbp - LS_VALUES], 0
    jz .ls_run
    mov rdi, [rbp - LS_VALUES]
    mov rsi, [rbp - LS_N]
    call ls_reverse_array

.ls_run:
    lea rdi, [rbp - LS_MS]
    mov rsi, [rbp - LS_KEYS]
    mov rdx, [rbp - LS_VALUES]
    mov rcx, [rbp - LS_N]
    call list_timsort
    cmp eax, -1
    je .ls_failed

    mov r13d, 1                    ; the sort itself succeeded
    jmp .ls_unwind
.ls_failed:
    xor r13d, r13d
.ls_unwind:
    ; --- the key array, whose contents are owned references --------------
    cmp qword [rbp - LS_KEY], 0
    jz .ls_no_keyarr
    mov r14, [rbp - LS_KEYS]
    xor r15d, r15d
.ls_free_keys:
    cmp r15, [rbp - LS_NK]
    jae .ls_free_keyarr
    mov rdi, [r14 + r15*8]
    push r14
    push r15
    DECREF_V rdi, rcx
    pop r15
    pop r14
    inc r15
    jmp .ls_free_keys
.ls_free_keyarr:
    mov rdi, r14
    call ap_free
.ls_no_keyarr:

    ; --- the other half of reverse=, on the items alone ------------------
    ; The keys are gone; only the array that goes back into the list is left
    ; to un-reverse.
    cmp qword [rbp - LS_REV], 0
    jz .ls_restore
    mov rdi, [rbp - LS_ITEMS]
    mov rsi, [rbp - LS_N]
    call ls_reverse_array

.ls_restore:
    ; --- did anything reach the list while it was empty? -----------------
    mov rbx, [rbp - LS_LIST]
    OBJ_LOCK rbx
    mov r14, [rbx + PyListObject.ob_item]   ; what the mutation left, if any
    mov r15, [rbx + PyListObject.ob_size]
    mov rdx, [rbx + PyListObject.allocated] ; -1 unless a mutator touched it
    mov rax, [rbp - LS_ITEMS]
    mov [rbx + PyListObject.ob_item], rax
    mov rax, [rbp - LS_ALLOC]
    mov [rbx + PyListObject.allocated], rax
    mov rax, [rbp - LS_N]
    mov [rbx + PyListObject.ob_size], rax
    OBJ_UNLOCK rbx
    test r14, r14
    jnz .ls_mutated
    cmp rdx, -1
    jne .ls_mutated_empty

    test r13d, r13d
    jz .ls_error_return
    RET_NONE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ls_mutated:
    ; Somebody put items into the list while the sort held its array.  Ours
    ; is back in place; theirs has to be released, element by element,
    ; because nothing else owns those references.
    xor ebx, ebx
.ls_mut_loop:
    cmp rbx, r15
    jae .ls_mut_done
    mov rdi, [r14 + rbx*8]
    DECREF_V rdi, rcx
    inc rbx
    jmp .ls_mut_loop
.ls_mut_done:
    mov rdi, r14
    call ap_free
.ls_mutated_empty:
    test r13d, r13d
    jz .ls_error_return          ; there is already an exception to report
    SET_EXC exc_ValueError_type, "list modified during sort"
    jmp .ls_error_have

.ls_unlock_sorting:
    OBJ_UNLOCK rbx
    call set_list_sorting_error
    jmp .ls_error_have

.ls_trivial_locked:
    cmp qword [rbp - LS_KEY], 0
    jz .ls_trivial_unlock_done
    cmp r12, 1
    jne .ls_trivial_unlock_done
    mov rdi, [rax]                 ; items[0], a Value
    INCREF_V rdi, rcx
    OBJ_UNLOCK rbx
    sub rsp, 16
    mov [rsp], rdi
    mov rdi, [rbp - LS_KEY]
    mov rsi, rsp
    mov edx, 1
    call obj_call_n                ; err: checked below after dropping pinned item
    mov r12, rax
    mov rdi, [rsp]
    add rsp, 16
    DECREF_V rdi, rcx
    test r12, r12
    jz .ls_error_return
    XDECREF_V r12, rcx             ; only whether it could be computed
    jmp .ls_trivial_done
.ls_trivial_unlock_done:
    OBJ_UNLOCK rbx
.ls_trivial_done:
    RET_NONE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ls_error_return:
    ; Something raised -- a key, a comparison, or a __lt__ that mutated the
    ; list.  The array is already back where it belongs.
    EXC_RAISED_SINCE [rbp - LS_EXC], rax, .ls_error_have
    SET_EXC exc_ValueError_type, "sort failed"
.ls_error_have:
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ls_kw_bad:
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rdi, [rbx + r9 * 8]
    add rsp, 16                 ; drop parked args and nargs (keeps 16-alignment)
    call ls_bad_keyword
    jmp .ls_error_have
.ls_kw_raised:
    add rsp, 16                 ; the args and nargs parked across the keywords
    jmp .ls_error_have
.ls_too_many:
    SET_EXC exc_TypeError_type, "sort() takes no positional arguments"
    jmp .ls_error_have
END_FUNC list_method_sort

;; ============================================================================
;; ls_bad_keyword(rdi = name Value) -> void with TypeError pending
;; "'<name>' is an invalid keyword argument for sort()".
;; ============================================================================
DEF_FUNC_LOCAL ls_bad_keyword
    push rbx
    push r12
    mov r12, rdi
    CSTRING rdi, "'%s' is an invalid keyword argument for sort()"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    xor edx, edx
    mov ecx, 1
    extern str_mod_impl
    call str_mod_impl           ; err: release the format before checking
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    test r12, r12
    jz .out
    lea rdi, [rel exc_TypeError_type]
    mov rsi, r12
    extern exc_new
    call exc_new
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rdi, rbx
    extern exc_install
    call exc_install
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC ls_bad_keyword

;; ============================================================================
;; ls_reverse_array(rdi = Value[], rsi = n) -> void
;;
;; reverse= is done by reversing the input and reversing the result, which is
;; what keeps the sort stable; this is both halves of it.  Values, so there is
;; no refcount traffic: the array owns exactly what it owned before.
;; ============================================================================
DEF_FUNC_LOCAL ls_reverse_array
    call list_reverse_values
    leave
    ret
END_FUNC ls_reverse_array

;; ============================================================================
;; list_method_index(args, nargs) -> SmallInt index
;; args[0]=self, args[1]=value, optional args[2]=start, args[3]=stop
;; Linear scan with identity check then __eq__ protocol
;; Fails: 0
;; ============================================================================
LI_LIST   equ 8
LI_VPAY   equ 16   ; value payload
LI_IDX    equ 32
LI_SIZE   equ 40
LI_ARGS   equ 48   ; save args pointer
LI_NARGS  equ 56   ; save nargs
LI_FRAME  equ 64            ; + 2 pushes = 80, 16-aligned
DEF_FUNC list_method_index, LI_FRAME
    push rbx
    push r12

    mov [rbp - LI_ARGS], rdi  ; save args
    mov [rbp - LI_NARGS], rsi ; save nargs
    mov rax, [rdi]           ; self
    mov [rbp - LI_LIST], rax
    mov rax, [rdi + ARG1]      ; args[1], the value to find
    mov [rbp - LI_VPAY], rax    ; kept whole: obj_richcompare_bool takes a Value
    mov rcx, [rbp - LI_LIST]
    mov rcx, [rcx + PyListObject.ob_size]

    ; Default stop = list size
    mov [rbp - LI_SIZE], rcx

    ; Default start = 0
    mov qword [rbp - LI_IDX], 0

    ; Check for optional start arg (nargs >= 3)
    cmp qword [rbp - LI_NARGS], 3
    jl .li_have_bounds
    ; Get start from args[2]
    mov rax, [rbp - LI_ARGS]
    mov rdi, [rax + ARG2]      ; args[2] payload
    call obj_as_slice_index
    ERR_M1 .index_error
    ; Handle negative start
    test rax, rax
    jns .li_start_pos
    add rax, [rbp - LI_SIZE]  ; start += len
    test rax, rax
    jns .li_start_pos
    xor eax, eax              ; clamp to 0
.li_start_pos:
    mov [rbp - LI_IDX], rax

    ; Check for optional stop arg (nargs >= 4)
    cmp qword [rbp - LI_NARGS], 4
    jl .li_have_bounds
    ; Get stop from args[3]
    mov rax, [rbp - LI_ARGS]
    mov rdi, [rax + ARG3]      ; args[3] payload
    call obj_as_slice_index
    ERR_M1 .index_error
    ; Handle negative stop
    test rax, rax
    jns .li_stop_pos
    add rax, [rbp - LI_SIZE]  ; stop += len
    test rax, rax
    jns .li_stop_pos
    xor eax, eax              ; clamp to 0
.li_stop_pos:
    ; Clamp stop to list size
    mov rcx, [rbp - LI_LIST]
    mov rcx, [rcx + PyListObject.ob_size]
    cmp rax, rcx
    jle .li_stop_ok
    mov rax, rcx
.li_stop_ok:
    mov [rbp - LI_SIZE], rax

.li_have_bounds:

.index_loop:
    mov rax, [rbp - LI_IDX]
    cmp rax, [rbp - LI_SIZE]
    jge .index_not_found
    mov rbx, [rbp - LI_LIST]
    OBJ_LOCK rbx
    cmp rax, [rbx + PyListObject.ob_size]
    jge .index_unlock_not_found

    mov rcx, [rbx + PyListObject.ob_item]
    mov rdi, [rcx + rax * 8]    ; the element Value

    mov rsi, [rbp - LI_VPAY]
    VALUE_EQ_FAST rdi, rsi, rdx, .index_unlock_found, .index_unlock_next
    INCREF_V rdi, rdx
    OBJ_UNLOCK rbx
    mov r12, rdi                ; save pinned element across obj_richcompare_bool
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: checked below after dropping pin
    push rax
    push rax
    DECREF_V r12, rcx
    pop rax
    pop rax
    cmp eax, -1
    je .index_error
    test eax, eax
    jnz .index_found
    jmp .index_next

.index_unlock_next:
    OBJ_UNLOCK rbx
.index_next:
    inc qword [rbp - LI_IDX]
    jmp .index_loop

.index_unlock_found:
    OBJ_UNLOCK rbx
.index_found:
    mov rdi, [rbp - LI_IDX]
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret

.index_error:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.index_unlock_not_found:
    OBJ_UNLOCK rbx
.index_not_found:
    ; CPython names the value it could not find, through its repr.
    mov rsi, [rbp - LI_VPAY]
    CSTRING rdx, " is not in list"
    CSTRING rdi, ""
    extern set_value_error_with_repr2
    call set_value_error_with_repr2
    jmp .index_error
END_FUNC list_method_index

;; ============================================================================
;; list_method_count(args, nargs) -> SmallInt
;; args[0]=self, args[1]=value
;; Fails: 0
;; ============================================================================
LC_IDX    equ 8
LC_FRAME  equ 16            ; + 4 pushes = 48, 16-aligned

DEF_FUNC list_method_count, LC_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, [rdi]          ; self
    mov r12, [rdi + ARG1]      ; the value Value
    xor r14d, r14d          ; count = 0
    mov qword [rbp - LC_IDX], 0

.count_loop:
    mov rcx, [rbp - LC_IDX]
    OBJ_LOCK rbx
    mov r13, [rbx + PyListObject.ob_size]
    cmp rcx, r13
    jge .count_unlock_done

    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + rcx * 8]    ; the element Value
    mov rsi, r12
    VALUE_EQ_FAST rdi, rsi, rdx, .count_unlock_hit, .count_unlock_next
    INCREF_V rdi, rdx
    OBJ_UNLOCK rbx
    mov r13, rdi                ; save pinned element
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: checked below after dropping pin
    push rax
    push rax
    DECREF_V r13, rcx
    pop rax
    pop rax
    cmp eax, -1
    je .count_error
    test eax, eax
    jz .count_next
.count_hit:
    inc r14
    jmp .count_next

.count_unlock_hit:
    OBJ_UNLOCK rbx
    inc r14
    jmp .count_next
.count_unlock_next:
    OBJ_UNLOCK rbx
.count_next:
    inc qword [rbp - LC_IDX]
    jmp .count_loop

.count_unlock_done:
    OBJ_UNLOCK rbx
.count_done:
    mov rdi, r14
    call val_from_i64
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.count_error:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_method_count

;; ============================================================================
;; list_method_copy(args, nargs) -> new list (shallow copy)
;; args[0]=self
;; ============================================================================
DEF_FUNC list_method_copy, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    ; Delegate to list_copy (src/pyo/list.asm), which performs one ap_memcpy
    ; and one INCREF loop instead of appending element by element.
    mov rdi, [rdi]          ; self
    extern list_copy
    call list_copy
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_method_copy

;; ============================================================================
;; list.__getitem__(self, key) → calls list_subscript
;; ============================================================================
extern list_subscript
;; ============================================================================
;; tuple dunders.  tuple_type.tp_dict held only index and count, so
;; hasattr((1,), '__getitem__') was False and the operators worked solely
;; through the type slots -- which is what CPython's seq_tests probes.
;; ============================================================================






;; list_method_getitem(rdi = args, rsi = nargs) -> rax = item Value, or 0 on error
DEF_FUNC_BARE list_method_getitem
    REQUIRE_SELF_BARE list_type, "__getitem__"
    mov rax, [rdi]          ; self
    mov rsi, [rdi + ARG1]     ; key payload
    mov rdi, rax
    jmp list_subscript
END_FUNC list_method_getitem

;; ============================================================================
;; list_method_setitem(rdi = args, rsi = nargs) -> rax = None Value, or 0 on error
;; ============================================================================
extern list_ass_subscript
DEF_FUNC list_method_setitem
    REQUIRE_SELF list_type, "__setitem__"
    mov rax, [rdi]          ; self
    mov rsi, [rdi + ARG1]      ; args[1] = key   (already a Value)
    mov rdx, [rdi + ARG2]     ; args[2] = value (already a Value)
    mov rdi, rax
    call list_ass_subscript
    ERR_M1 .ldsi_fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.ldsi_fail:
    xor eax, eax
    leave
    ret
END_FUNC list_method_setitem

;; ============================================================================
;; list_method_delitem(rdi = args, rsi = nargs) -> rax = None Value, or 0 on error
;; ============================================================================
DEF_FUNC list_method_delitem
    REQUIRE_SELF list_type, "__delitem__"
    mov rax, [rdi]          ; self
    mov rsi, [rdi + ARG1]     ; key payload
    xor edx, edx            ; a NULL value Value means "delete"
    mov rdi, rax
    call list_ass_subscript
    ERR_M1 .lddi_fail
    RET_NONE
    leave
    ret
.lddi_fail:
    xor eax, eax
    leave
    ret
END_FUNC list_method_delitem

;; ============================================================================
;; list_method_contains(rdi = args, rsi = nargs) -> rax = bool Value, or 0 on error
;; ============================================================================
extern list_contains
DEF_FUNC list_method_contains
    REQUIRE_SELF list_type, "__contains__"
    mov rax, [rdi]          ; self
    mov rsi, [rdi + ARG1]     ; item payload
    mov rdi, rax
    call list_contains
    ERR_M1 .ldc_fail
    ; eax = 0 or 1 → return bool
    test eax, eax
    jz .ldc_false
    lea rax, [rel bool_true]
    jmp .ldc_done
.ldc_false:
    lea rax, [rel bool_false]
.ldc_done:
    INCREF rax
    leave
    ret
.ldc_fail:
    xor eax, eax                ; an element's __eq__ raised
    leave
    ret
END_FUNC list_method_contains

;; ============================================================================
;; list_method_len(rdi = args, rsi = nargs) -> rax = int Value, or 0 on error
;; ============================================================================
DEF_FUNC list_method_len
    REQUIRE_SELF list_type, "__len__"
    mov rax, [rdi]          ; self
    mov rax, [rax + PyListObject.ob_size]
    mov rdi, rax
    call val_from_i64
    leave
    ret
END_FUNC list_method_len

;; ============================================================================
;; list_method_iadd(rdi = args, rsi = nargs) -> rax = self Value, or 0 on error
;; ============================================================================
extern list_inplace_concat
DEF_FUNC_BARE list_method_iadd
    REQUIRE_SELF_BARE list_type, "__iadd__"
    ; Both operands go through as VALUES: list_inplace_concat unpacks them
    ; itself, and unpacking here first left an immediate's payload where a
    ; Value belonged -- `[1].__iadd__(0)` named no type at all, because the
    ; payload of 0 is 0 and nothing has that type.
    mov rax, [rdi]          ; self
    mov rsi, [rdi + ARG1]      ; other
    mov rdi, rax
    jmp list_inplace_concat
END_FUNC list_method_iadd

;; ============================================================================
;; list.__init__(self, [iterable]) → re-initialize list
;; Uses list_extend to populate from iterable after clearing.
;; ============================================================================
;; ============================================================================
;; container_method_new(args, nargs) -> a new empty instance of args[0]
;;
;; list, tuple, dict and set had no __new__ in their type dicts, so
;; super().__new__(cls, seq) inside a subclass's own __new__ found nothing.
;; It is registered as a staticmethod, as CPython does: __new__ takes the
;; class explicitly and must not be bound to anything.
;; Fails: 0
;; ============================================================================
extern instance_new
extern builtin_sub_init_base
extern tuple_sub_fill
extern set_sub_fill
extern frozenset_type
extern type_is_subtype
CDN_INST  equ 8             ; the new instance, until it is returned
CDN_FRAME equ 8             ; + 3 pushes = 32, 16-aligned
DEF_FUNC container_method_new, CDN_FRAME
    push rbx
    push r12
    push r13

    test rsi, rsi
    jz .cdn_error
    mov rbx, [rdi]              ; cls
    mov r12, rdi                ; args
    mov r13, rsi                ; nargs

    V_TEST_PTR rbx, rax
    ja .cdn_error

    mov rdi, rbx
    call instance_new
    mov [rbp - CDN_INST], rax
    mov rdi, rax
    call builtin_sub_init_base
    mov rax, [rbp - CDN_INST]

    ; tuple is immutable, so its contents arrive here rather than through
    ; __init__.
    mov rcx, [rbx + PyTypeObject.tp_flags]
    test rcx, TYPE_FLAG_TUPLE_SUBCLASS
    jz .cdn_check_frozen
    mov rdi, rax
    lea rsi, [r12 + ARG1]          ; the arguments after cls
    lea rdx, [r13 - 1]
    call tuple_sub_fill
    ERR_M1 .cdn_fill_failed
    mov rax, [rbp - CDN_INST]
    jmp .cdn_done

.cdn_check_frozen:
    ; frozenset is immutable for the same reason and has to arrive the same
    ; way: it has no __init__, as CPython's has none.  A SET subclass does,
    ; and fills there, so only the frozen side is served here -- the subclass
    ; flag is on both types and the MRO is what tells them apart.
    mov rcx, [rbx + PyTypeObject.tp_flags]
    test rcx, TYPE_FLAG_SET_SUBCLASS
    jz .cdn_done
    mov rdi, rbx
    lea rsi, [rel frozenset_type]
    call type_is_subtype
    test eax, eax
    jz .cdn_not_frozen
    mov rdi, [rbp - CDN_INST]
    lea rsi, [r12 + ARG1]          ; the arguments after cls
    lea rdx, [r13 - 1]
    call set_sub_fill
    ERR_M1 .cdn_fill_failed
.cdn_not_frozen:
    mov rax, [rbp - CDN_INST]

.cdn_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret

.cdn_error:
    SET_EXC exc_TypeError_type, "__new__() takes a class argument"
    jmp .cdn_fail
.cdn_fill_failed:
    mov rdi, [rbp - CDN_INST]   ; the instance, which nothing else holds
    call obj_decref
.cdn_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC container_method_new

;; ============================================================================
;; list_method_init(args, nargs) -> None    -- list.__init__
;;
;; `list()` takes no keyword arguments, and CPython refuses them here with one
;; carve-out that its generated code spells out: the refusal applies only when
;; the receiver IS a list, or when its type has not overridden __new__.  A
;; subclass with its own __new__ has already absorbed the keywords, and list's
;; init is then entitled to ignore whatever is left -- `WithNew([1, 2],
;; newarg=3)` works in CPython and has to work here.
;;
;; The keyword VALUES sit in the argument array after the positional ones, so
;; where they are ignored the count comes down by as many; otherwise the first
;; of them would be read as the iterable.
;; Fails: 0
;; ============================================================================
LDI_ARGS  equ 8
LDI_NARGS equ 16
LDI_OWNER equ 24
LDI_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC list_method_init, LDI_FRAME
    push rbx
    push r12

    mov rbx, rdi            ; save args ptr
    mov r12, rsi            ; save nargs

    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .ldi_kw_done
    mov qword [gs:ThreadState.kw_names_pending], 0     ; consumed, whichever way this goes
    mov rcx, [rax + PyTupleObject.ob_size]
    sub r12, rcx                            ; the positional count alone

    mov rax, [rbx]                          ; self
    mov rax, [rax + PyObject.ob_type]
    lea rcx, [rel list_type]
    cmp rax, rcx
    je .ldi_no_keywords                     ; the receiver IS a list

    mov [rbp - LDI_ARGS], rbx
    mov [rbp - LDI_NARGS], r12
    mov qword [rbp - LDI_OWNER], 0
    mov rdi, rax
    CSTRING rsi, "__new__"
    lea rdx, [rbp - LDI_OWNER]
    extern dunder_lookup_owner
    call dunder_lookup_owner
    DECREF_V rax, rcx
    mov rax, [rbp - LDI_OWNER]              ; the type whose dict answered
    mov rbx, [rbp - LDI_ARGS]
    mov r12, [rbp - LDI_NARGS]
    test rax, rax
    jz .ldi_no_keywords
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .ldi_no_keywords                     ; still list's own __new__
.ldi_kw_done:
    cmp r12, 2
    ja .ldi_too_many

    ; self = args[0]
    mov rax, [rbx]          ; self (list)

    ; A second __init__ starts from empty, and releases what was there.
    mov rdi, rax
    call list_clear

    ; If nargs >= 2, use list_extend to add items from args[1]
    cmp r12, 2
    jl .ldi_done

    ; Build args for list_extend: args[0]=self, args[1]=iterable
    ; Our args are already in the right format: [self, iterable, ...]
    mov rdi, rbx            ; args ptr (already has self + iterable)
    mov esi, 2                      ; nargs = 2
    call list_method_extend
    ; Propagate any exception raised while iterating args[1] instead of
    ; returning None over it.
    ERR_NULL .ldi_fail

.ldi_done:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.ldi_too_many:
    lea rsi, [r12 - 1]
    CSTRING rdi, "list expected at most 1 argument, got "
    xor edx, edx
    extern set_type_error_counted
    call set_type_error_counted
    jmp .ldi_fail
.ldi_no_keywords:
    SET_EXC exc_TypeError_type, "list() takes no keyword arguments"
.ldi_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_method_init

;; ============================================================================
;; list_method_clear(args, nargs) -> None
;; args[0]=self
;; Fails: 0
;; ============================================================================
DEF_FUNC list_method_clear, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    push r12
    push r13

    mov rbx, [rdi]          ; self
    ; Check if list is being sorted (ob_item == NULL)
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lcl_sorting
    mov rdi, rbx
    call list_clear                 ; detaches before it releases

    RET_NONE
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lcl_sorting:
    call set_list_sorting_error
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_method_clear

;; ============================================================================
;; list_method_extend(args, nargs) -> None
;; args[0]=self, args[1]=iterable (list, tuple, or generic iterable)
;; Fails: 0
;; ============================================================================
LE_SELF   equ 8
LE_ITER   equ 16
LE_EXC    equ 24            ; current_exception before the iteration started
LE_FRAME  equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC list_method_extend, LE_FRAME
    push rbx
    push r12
    push r13

    mov rbx, [rdi]           ; self
    ; Check if list is being sorted (ob_item == NULL)
    cmp qword [rbx + PyListObject.ob_item], 0
    je .extend_sorting
    mov r12, [rdi + ARG1]      ; iterable Value
    mov [rbp - LE_SELF], rbx

    ; Check iterable type for fast paths
    V_TEST_PTR r12, rax
    ja .extend_type_error   ; a non-pointer is never iterable

    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, list_type
    je .extend_list
    IS_TYPE rax, tuple_type
    je .extend_tuple
    extern dict_type
    IS_TYPE rax, dict_type
    je .extend_dict_keys
    extern dict_keys_view_type
    IS_TYPE rax, dict_keys_view_type
    je .extend_dict_view_keys
    extern dict_values_view_type
    IS_TYPE rax, dict_values_view_type
    je .extend_dict_view_vals
    extern set_type
    IS_TYPE rax, set_type
    je .extend_set
    IS_TYPE rax, frozenset_type
    je .extend_set
    IS_TYPE rax, str_type
    jne .extend_generic
    mov r13, [r12 + PyStrObject.ob_size]
    cmp r13, [r12 + PyStrObject.ob_length]
    jne .extend_generic
    test r13, r13
    jz .extend_done

    ; Exact ASCII str: verify no raw high-bit bytes (malformed UTF-8 with
    ; ob_size == ob_length), then grow once and fill from immortal str_char_table.
    lea rsi, [r12 + PyStrObject.data]
    xor ecx, ecx
    mov rdx, 0x8080808080808080
.extend_str_chk_w:
    lea rax, [rcx + 8]
    cmp rax, r13
    ja .extend_str_chk_b
    test [rsi + rcx], rdx
    jnz .extend_generic
    add rcx, 8
    jmp .extend_str_chk_w
.extend_str_chk_b:
    cmp rcx, r13
    jae .extend_str_ascii_ok
    test byte [rsi + rcx], 0x80
    jnz .extend_generic
    inc rcx
    jmp .extend_str_chk_b
.extend_str_ascii_ok:
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .extend_str_sorting
    mov rax, [rbx + PyListObject.ob_size]
    lea rdx, [rax + r13]
    cmp rdx, [rbx + PyListObject.allocated]
    jbe .extend_str_room
    mov rcx, [rbx + PyListObject.allocated]
    shl rcx, 1
    cmp rcx, rdx
    jae .extend_str_cap
    mov rcx, rdx
.extend_str_cap:
    mov rdi, rbx
    mov rsi, rcx
    call list_grow_items
.extend_str_room:
    mov rax, [rbx + PyListObject.ob_size]
    mov rdx, [rbx + PyListObject.ob_item]
    lea rdx, [rdx + rax * 8]
    add rax, r13
    mov [rbx + PyListObject.ob_size], rax
    lea rsi, [r12 + PyStrObject.data]
    lea rdi, [rel str_char_table]
    xor ecx, ecx
.extend_str_loop:
    movzx r8d, byte [rsi + rcx]
    shl r8d, 6
    lea r9, [rdi + r8]
    mov [rdx + rcx * 8], r9
    inc rcx
    cmp rcx, r13
    jb .extend_str_loop
    OBJ_UNLOCK rbx
    jmp .extend_done
.extend_str_sorting:
    OBJ_UNLOCK rbx
    jmp .extend_sorting

    ; A list and a tuple share the same shape -- a contiguous Value array and
    ; a size -- so both use list_extend_from_array, which grows once, copies
    ; once, and handles self-extension (l.extend(l)).
.extend_list:
    mov rdi, [rbp - LE_SELF]
    mov rsi, r12
    extern list_extend_from_list
    call list_extend_from_list
    ERR_M1 .extend_iter_raised
    jmp .extend_done

.extend_tuple:
    mov rdx, [r12 + PyTupleObject.ob_size]
    mov rsi, [r12 + PyTupleObject.ob_item]

.extend_from_array:
    mov rdi, [rbp - LE_SELF]
    extern list_extend_from_array
    call list_extend_from_array
    ERR_M1 .extend_iter_raised
    jmp .extend_done

.extend_dict_view_keys:
    mov r12, [r12 + PyDictViewObject.dv_dict]
.extend_dict_keys:
    mov rdi, [rbp - LE_SELF]
    mov rsi, r12
    xor edx, edx
    extern list_extend_from_dict
    call list_extend_from_dict
    ERR_M1 .extend_iter_raised
    jmp .extend_done

.extend_dict_view_vals:
    mov rdi, [rbp - LE_SELF]
    mov rsi, [r12 + PyDictViewObject.dv_dict]
    mov edx, 1
    call list_extend_from_dict
    ERR_M1 .extend_iter_raised
    jmp .extend_done

.extend_set:
    mov rdi, [rbp - LE_SELF]
    mov rsi, r12
    extern list_extend_from_set
    call list_extend_from_set
    ERR_M1 .extend_iter_raised
    jmp .extend_done

.extend_generic:
    ; get_iterator_opt, not a tp_iter read: an object with __getitem__
    ; and no __iter__ is iterable, and the slot read rejected it.
    mov rdi, r12
    call get_iterator_opt
    ERR_PENDING .extend_iter_raised     ; __iter__ raised; nothing is held yet
    test rax, rax
    jz .extend_type_error
    mov [rbp - LE_ITER], rax

    ; Consult __len__ / __length_hint__ (matching CPython's list_extend).
    mov rdi, r12
    extern obj_length_hint
    call obj_length_hint
    ERR_M1 .extend_hint_failed

    DUNDER_EXC_SAVE [rbp - LE_EXC]
.extend_iter_loop:
    mov rdi, [rbp - LE_ITER]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz .extend_iter_done
    mov rdi, [rbp - LE_ITER]
    call rax                    ; tp_iternext(iter) → Value or NULL (0)
    test rax, rax
    jz .extend_iter_done        ; StopIteration

    ; Append item to list (steal-on-success; on -1, .extend_append_failed releases it)
    push rax
    sub rsp, 8                  ; 16-byte align
    mov rdi, [rbp - LE_SELF]
    mov rsi, rax
    call list_append_steal
    ERR_M1 .extend_append_failed
    add rsp, 16
    jmp .extend_iter_loop

.extend_iter_done:
    ; DECREF iterator
    mov rdi, [rbp - LE_ITER]
    call obj_decref

    EXC_RAISED_SINCE [rbp - LE_EXC], rcx, .extend_iter_raised
    jmp .extend_done            ; nothing pending: an ordinary exhaustion

.extend_append_failed:
    mov rdi, [rsp + 8]
    DECREF_V rdi, rsi
    add rsp, 16
    mov rdi, [rbp - LE_ITER]
    call obj_decref
.extend_iter_raised:
    RET_NULL    ; a NULL Value, with the exception pending
    pop r13
    pop r12
    pop rbx
    leave
    ret

.extend_done:
    RET_NONE
    pop r13
    pop r12
    pop rbx
    leave
    ret

.extend_type_error:
    mov rsi, r12
    CSTRING rdi, `'\x01' object is not iterable`
    extern set_type_error_with_name
    call set_type_error_with_name
    jmp .extend_iter_raised
.extend_sorting:
    call set_list_sorting_error
    jmp .extend_iter_raised
.extend_hint_failed:
    mov rdi, [rbp - LE_ITER]
    call obj_decref
    jmp .extend_iter_raised
END_FUNC list_method_extend

;; ============================================================================
;; list_method_remove(args, nargs) -> None
;; args[0]=self, args[1]=value
;; Removes first occurrence of value. Raises ValueError if not found.
;; Fails: 0
;; ============================================================================
DEF_FUNC list_method_remove, 8            ; 5 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, [rdi]          ; self (list)
    ; Check if list is being sorted (ob_item == NULL)
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lremove_sorting
    mov r12, [rdi + ARG1]      ; the value Value
    xor r14d, r14d          ; index = 0

.lremove_loop:
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lremove_unlock_sorting
    mov r13, [rbx + PyListObject.ob_size]
    cmp r14, r13
    jge .lremove_unlock_not_found

    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r14 * 8]    ; the element Value

    mov rsi, r12
    VALUE_EQ_FAST rdi, rsi, rdx, .lremove_found_locked, .lremove_unlock_next
    INCREF_V rdi, rdx
    OBJ_UNLOCK rbx
    mov r15, rdi                ; save pinned element
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: checked below after dropping pin
    push rax
    push rax
    DECREF_V r15, rcx
    pop rax
    pop rax
    cmp eax, -1
    je .lremove_error
    test eax, eax
    jnz .lremove_reacquire_found
    jmp .lremove_next

.lremove_unlock_next:
    OBJ_UNLOCK rbx
.lremove_next:
    inc r14
    jmp .lremove_loop

.lremove_reacquire_found:
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lremove_unlock_sorting
    cmp r14, [rbx + PyListObject.ob_size]
    jge .lremove_unlock_done

.lremove_found_locked:
    ; r14 = index of found item; OBJ_LOCK rbx HELD
    mov rax, [rbx + PyListObject.ob_item]
    mov r12, [rax + r14 * 8]        ; removed Value, released after OBJ_UNLOCK

    lea rdi, [rax + r14 * 8]
    lea rsi, [rdi + 8]
    mov rdx, [rbx + PyListObject.ob_size]
    sub rdx, r14
    dec rdx
    shl rdx, 3
    jz .lremove_shrink
    call ap_memmove

.lremove_shrink:
    dec qword [rbx + PyListObject.ob_size]
    OBJ_UNLOCK rbx

    ; DECREF the removed item outside lock
    mov rdi, r12
    DECREF_V rdi, rsi
    jmp .lremove_ret_none

.lremove_unlock_done:
    OBJ_UNLOCK rbx
.lremove_ret_none:
    RET_NONE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lremove_error:
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lremove_unlock_not_found:
    OBJ_UNLOCK rbx
.lremove_not_found:
    SET_EXC exc_ValueError_type, "list.remove(x): x not in list"
    jmp .lremove_error
.lremove_unlock_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK rbx
.lremove_sorting:
    call set_list_sorting_error
    jmp .lremove_error
END_FUNC list_method_remove

;; ============================================================================
;; list_method_reversed(args, nargs) -> reversed iterator
;; args[0]=self
;; ============================================================================
extern list_rev_iter_type
DEF_FUNC list_method_reversed, 8            ; 1 push, so rsp is 16-aligned
    push rbx

    mov rbx, [rdi]            ; self (list)

    ; Allocate PyListIterObject (gc_alloc + tracked, same layout as builtin_reversed).
    mov edi, PyListIterObject_size
    lea rsi, [rel list_rev_iter_type]
    extern gc_alloc
    call gc_alloc

    mov [rax + PyListIterObject.it_seq], rbx       ; it_seq = self
    INCREF rbx
    OBJ_LOCK rbx
    mov rcx, [rbx + PyListObject.ob_size]
    OBJ_UNLOCK rbx
    dec rcx                   ; it_index = ob_size - 1
    mov [rax + PyListIterObject.it_index], rcx

    mov rbx, rax                ; self is not needed past here
    mov rdi, rax
    extern gc_track
    call gc_track
    mov rax, rbx

    pop rbx
    leave
    ret
END_FUNC list_method_reversed


