; heapq.asm - native `_heapq` module (CPython Modules/_heapqmodule.c).
;
; Implements all 8 positional-only heap operations in x86-64 assembly:
;   - heappush(heap, item)
;   - heappop(heap)
;   - heapify(heap)
;   - heapreplace(heap, item)
;   - heappushpop(heap, item)
;   - _heapify_max(heap)
;   - _heappop_max(heap)
;   - _heapreplace_max(heap, item)
; plus `__about__`.
;
; Matches CPython's reentrancy safety: every comparison INCREFs both operands,
; re-fetches `list.ob_item` afterward, and raises RuntimeError("list changed
; size during iteration") if `ob_size` changed during `__lt__`.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern builtin_func_new_checked
extern dict_new
extern dict_set_str
extern exc_IndexError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern list_append
extern list_type
extern module_new
extern none_singleton
extern obj_decref
extern obj_richcompare_bool
extern set_exception
extern str_from_cstr_heap
extern type_is_subtype

section .text

;; ============================================================================
;; hq_check_list(rdi = Value) -> rax = PyListObject* or 0 (TypeError set)
;; Verifies that Value is an instance of list (or a list subclass).
;; Fails: 0
;; ============================================================================
HQCL_VAL   equ 8
HQCL_FRAME equ 16                       ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hq_check_list, HQCL_FRAME
    mov [rbp - HQCL_VAL], rdi
    V_TEST_PTR rdi, rax
    ja .bad
    test rdi, rdi
    jz .bad
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel list_type]
    cmp rax, rcx
    je .ok
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jz .bad
    mov rdi, [rbp - HQCL_VAL]
.ok:
    mov rax, rdi
    leave
    ret
.bad:
    FAIL exc_TypeError_type, "heap argument must be a list", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_check_list

;; ============================================================================
;; hq_siftdown(rdi = list, rsi = startpos, rdx = pos, ecx = is_max) -> int (0 or -1)
;; Sifts item at `pos` toward `startpos` (min-heap when is_max==0, max-heap when 1).
;; Fails: -1
;; ============================================================================
SD_HEAP   equ 8
SD_START  equ 16
SD_POS    equ 24
SD_SIZE   equ 32
SD_ISMAX  equ 40
SD_PPOS   equ 48
SD_NEW    equ 56
SD_PAR    equ 64
SD_FRAME  equ 64                        ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL hq_siftdown, SD_FRAME
    mov [rbp - SD_HEAP], rdi
    mov [rbp - SD_START], rsi
    mov [rbp - SD_POS], rdx
    mov [rbp - SD_ISMAX], rcx

    mov rax, [rdi + PyListObject.ob_size]
    mov [rbp - SD_SIZE], rax
    cmp rdx, rax
    jae .oob

.loop:
    mov rax, [rbp - SD_POS]
    cmp rax, [rbp - SD_START]
    jle .ok
    lea rcx, [rax - 1]
    shr rcx, 1
    mov [rbp - SD_PPOS], rcx

    mov r8, [rbp - SD_HEAP]
    mov r8, [r8 + PyListObject.ob_item]
    mov r9, [r8 + rax*8]                ; newitem
    mov r10, [r8 + rcx*8]               ; parent
    INCREF_V r9, r11
    INCREF_V r10, r11
    mov [rbp - SD_NEW], r9
    mov [rbp - SD_PAR], r10

    ; Min-heap: newitem < parent; Max-heap: parent < newitem
    cmp qword [rbp - SD_ISMAX], 0
    jne .cmp_max
    mov rdi, r9
    mov rsi, r10
    jmp .do_cmp
.cmp_max:
    mov rdi, r10
    mov rsi, r9
.do_cmp:
    mov edx, PY_LT
    call obj_richcompare_bool           ; err: checked via eax < 0 after decrefs
    push rax
    sub rsp, 8
    mov rax, [rbp - SD_PAR]
    DECREF_V rax, rcx
    mov rax, [rbp - SD_NEW]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax

    test eax, eax
    js .fail
    mov r8, [rbp - SD_HEAP]
    mov rcx, [r8 + PyListObject.ob_size]
    cmp rcx, [rbp - SD_SIZE]
    jne .size_changed
    test eax, eax
    jz .ok

    ; Swap arr[parentpos] and arr[pos] (re-reading ob_item)
    mov r8, [r8 + PyListObject.ob_item]
    mov rcx, [rbp - SD_PPOS]
    mov rdx, [rbp - SD_POS]
    mov r9, [r8 + rcx*8]
    mov r10, [r8 + rdx*8]
    mov [r8 + rcx*8], r10
    mov [r8 + rdx*8], r9
    mov [rbp - SD_POS], rcx
    jmp .loop

.ok:
    xor eax, eax
    leave
    ret
.oob:
    FAIL exc_IndexError_type, "index out of range", .fail
.size_changed:
    FAIL exc_RuntimeError_type, "list changed size during iteration", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC hq_siftdown

;; ============================================================================
;; hq_siftup(rdi = list, rsi = pos, edx = is_max) -> int (0 or -1)
;; Bubbles smaller (or larger for max-heap) child up until a leaf, then calls
;; hq_siftdown(heap, startpos, pos, is_max).
;; Fails: -1
;; ============================================================================
SU_HEAP   equ 8
SU_START  equ 16
SU_POS    equ 24
SU_END    equ 32
SU_LIMIT  equ 40
SU_ISMAX  equ 48
SU_CHILD  equ 56
SU_A      equ 64
SU_B      equ 72
SU_FRAME  equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL hq_siftup, SU_FRAME
    mov [rbp - SU_HEAP], rdi
    mov [rbp - SU_START], rsi
    mov [rbp - SU_POS], rsi
    mov [rbp - SU_ISMAX], rdx

    mov rax, [rdi + PyListObject.ob_size]
    mov [rbp - SU_END], rax
    cmp rsi, rax
    jae .oob
    shr rax, 1
    mov [rbp - SU_LIMIT], rax

.loop:
    mov rax, [rbp - SU_POS]
    cmp rax, [rbp - SU_LIMIT]
    jge .done_up

    lea rcx, [rax*2 + 1]                ; childpos = 2*pos + 1
    mov [rbp - SU_CHILD], rcx
    lea rdx, [rcx + 1]
    cmp rdx, [rbp - SU_END]
    jge .swap_child

    ; Compare left and right children
    mov r8, [rbp - SU_HEAP]
    mov r8, [r8 + PyListObject.ob_item]
    cmp qword [rbp - SU_ISMAX], 0
    jne .cmp_max
    ; Min-heap: a = arr[childpos], b = arr[childpos+1]; pick right when !(a < b)
    mov r9, [r8 + rcx*8]
    mov r10, [r8 + rdx*8]
    jmp .do_cmp
.cmp_max:
    ; Max-heap: a = arr[childpos+1], b = arr[childpos]; pick right when !(a < b)
    mov r9, [r8 + rdx*8]
    mov r10, [r8 + rcx*8]
.do_cmp:
    INCREF_V r9, r11
    INCREF_V r10, r11
    mov [rbp - SU_A], r9
    mov [rbp - SU_B], r10
    mov rdi, r9
    mov rsi, r10
    mov edx, PY_LT
    call obj_richcompare_bool           ; err: checked via eax < 0 after decrefs
    push rax
    sub rsp, 8
    mov rax, [rbp - SU_A]
    DECREF_V rax, rcx
    mov rax, [rbp - SU_B]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax

    test eax, eax
    js .fail
    mov r8, [rbp - SU_HEAP]
    mov rcx, [r8 + PyListObject.ob_size]
    cmp rcx, [rbp - SU_END]
    jne .size_changed
    ; Increment childpos when cmp == 0
    test eax, eax
    jnz .swap_child
    inc qword [rbp - SU_CHILD]

.swap_child:
    mov r8, [rbp - SU_HEAP]
    mov r8, [r8 + PyListObject.ob_item]
    mov rcx, [rbp - SU_CHILD]
    mov rdx, [rbp - SU_POS]
    mov r9, [r8 + rcx*8]
    mov r10, [r8 + rdx*8]
    mov [r8 + rcx*8], r10
    mov [r8 + rdx*8], r9
    mov [rbp - SU_POS], rcx
    jmp .loop

.done_up:
    mov rdi, [rbp - SU_HEAP]
    mov rsi, [rbp - SU_START]
    mov rdx, [rbp - SU_POS]
    mov rcx, [rbp - SU_ISMAX]
    call hq_siftdown                    ; err: returned directly (0 or -1)
    leave
    ret

.oob:
    FAIL exc_IndexError_type, "index out of range", .fail
.size_changed:
    FAIL exc_RuntimeError_type, "list changed size during iteration", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC hq_siftup

;; ============================================================================
;; hq_heappush_fn(rdi = args, rsi = nargs) -> None or 0
;; _heapq.heappush(heap, item)
;; ============================================================================
HPU_HEAP  equ 8
HPU_ITEM  equ 16
HPU_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hq_heappush_fn, HPU_FRAME
    NO_KEYWORDS_RET "heappush() takes no keyword arguments", .fail
    mov rax, [rdi + 8]
    mov [rbp - HPU_ITEM], rax
    mov rdi, [rdi]
    call hq_check_list
    ERR_NULL .fail
    mov [rbp - HPU_HEAP], rax

    mov rdi, rax
    mov rsi, [rbp - HPU_ITEM]
    call list_append
    ERR_M1 .fail

    mov rdi, [rbp - HPU_HEAP]
    xor esi, esi
    mov rdx, [rdi + PyListObject.ob_size]
    dec rdx
    xor ecx, ecx
    call hq_siftdown
    ERR_M1 .fail

    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heappush_fn

;; ============================================================================
;; hq_heappop_common(rdi = heap Value, esi = is_max) -> Value or 0
;; Shared implementation of heappop and _heappop_max.
;; ============================================================================
HPO_HEAP  equ 8
HPO_ISMAX equ 16
HPO_RET   equ 24
HPO_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hq_heappop_common, HPO_FRAME
    mov [rbp - HPO_ISMAX], rsi
    call hq_check_list
    ERR_NULL .fail
    mov [rbp - HPO_HEAP], rax

    mov rcx, [rax + PyListObject.ob_size]
    test rcx, rcx
    jz .empty

    ; Pop last element from list
    dec rcx
    mov [rax + PyListObject.ob_size], rcx
    mov r8, [rax + PyListObject.ob_item]
    mov r9, [r8 + rcx*8]                ; lastelt (transfers ownership from list)
    mov qword [r8 + rcx*8], 0
    test rcx, rcx
    jz .ret_last

    ; Move lastelt into slot 0 and return old slot 0
    mov r10, [r8]                       ; returnitem (transfers ownership)
    mov [r8], r9
    mov [rbp - HPO_RET], r10

    mov rdi, rax
    xor esi, esi
    mov rdx, [rbp - HPO_ISMAX]
    call hq_siftup
    ERR_M1 .fail_ret

    mov rax, [rbp - HPO_RET]
    leave
    ret
.ret_last:
    mov rax, r9
    leave
    ret
.fail_ret:
    mov rax, [rbp - HPO_RET]
    DECREF_V rax, rcx
    jmp .fail
.empty:
    FAIL exc_IndexError_type, "index out of range", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heappop_common

;; ============================================================================
;; hq_heappop_fn(rdi = args, rsi = nargs) -> Value or 0
;; ============================================================================
DEF_FUNC_LOCAL hq_heappop_fn
    NO_KEYWORDS_RET "heappop() takes no keyword arguments", .fail
    mov rdi, [rdi]
    xor esi, esi
    call hq_heappop_common
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heappop_fn

;; ============================================================================
;; hq_heappop_max_fn(rdi = args, rsi = nargs) -> Value or 0
;; ============================================================================
DEF_FUNC_LOCAL hq_heappop_max_fn
    NO_KEYWORDS_RET "_heappop_max() takes no keyword arguments", .fail
    mov rdi, [rdi]
    mov esi, 1
    call hq_heappop_common
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heappop_max_fn

;; ============================================================================
;; hq_heapreplace_common(rdi = heap Value, rsi = item Value, edx = is_max) -> Value or 0
;; Shared implementation of heapreplace and _heapreplace_max.
;; ============================================================================
HPR_HEAP  equ 8
HPR_ITEM  equ 16
HPR_ISMAX equ 24
HPR_RET   equ 32
HPR_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hq_heapreplace_common, HPR_FRAME
    mov [rbp - HPR_ITEM], rsi
    mov [rbp - HPR_ISMAX], rdx
    call hq_check_list
    ERR_NULL .fail
    mov [rbp - HPR_HEAP], rax

    cmp qword [rax + PyListObject.ob_size], 0
    je .empty

    mov r8, [rax + PyListObject.ob_item]
    mov r9, [r8]                        ; returnitem (transfers ownership)
    mov r10, [rbp - HPR_ITEM]
    INCREF_V r10, rcx
    mov [r8], r10
    mov [rbp - HPR_RET], r9

    mov rdi, rax
    xor esi, esi
    mov rdx, [rbp - HPR_ISMAX]
    call hq_siftup
    ERR_M1 .fail_ret

    mov rax, [rbp - HPR_RET]
    leave
    ret
.fail_ret:
    mov rax, [rbp - HPR_RET]
    DECREF_V rax, rcx
    jmp .fail
.empty:
    FAIL exc_IndexError_type, "index out of range", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heapreplace_common

;; ============================================================================
;; hq_heapreplace_fn(rdi = args, rsi = nargs) -> Value or 0
;; ============================================================================
DEF_FUNC_LOCAL hq_heapreplace_fn
    NO_KEYWORDS_RET "heapreplace() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    xor edx, edx
    call hq_heapreplace_common
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heapreplace_fn

;; ============================================================================
;; hq_heapreplace_max_fn(rdi = args, rsi = nargs) -> Value or 0
;; ============================================================================
DEF_FUNC_LOCAL hq_heapreplace_max_fn
    NO_KEYWORDS_RET "_heapreplace_max() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    mov edx, 1
    call hq_heapreplace_common
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heapreplace_max_fn

;; ============================================================================
;; hq_heappushpop_fn(rdi = args, rsi = nargs) -> Value or 0
;; _heapq.heappushpop(heap, item)
;; ============================================================================
HPP_HEAP  equ 8
HPP_ITEM  equ 16
HPP_TOP   equ 24
HPP_RET   equ 32
HPP_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hq_heappushpop_fn, HPP_FRAME
    NO_KEYWORDS_RET "heappushpop() takes no keyword arguments", .fail
    mov rax, [rdi + 8]
    mov [rbp - HPP_ITEM], rax
    mov rdi, [rdi]
    call hq_check_list
    ERR_NULL .fail
    mov [rbp - HPP_HEAP], rax

    cmp qword [rax + PyListObject.ob_size], 0
    je .ret_item

    mov r8, [rax + PyListObject.ob_item]
    mov r9, [r8]
    INCREF_V r9, rcx
    mov [rbp - HPP_TOP], r9

    mov rdi, r9
    mov rsi, [rbp - HPP_ITEM]
    mov edx, PY_LT
    call obj_richcompare_bool           ; err: checked via eax < 0 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - HPP_TOP]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax

    test eax, eax
    js .fail
    test eax, eax
    jz .ret_item

    mov r8, [rbp - HPP_HEAP]
    cmp qword [r8 + PyListObject.ob_size], 0
    je .empty
    mov r9, [r8 + PyListObject.ob_item]
    mov r10, [r9]
    mov rcx, [rbp - HPP_ITEM]
    INCREF_V rcx, rdx
    mov [r9], rcx
    mov [rbp - HPP_RET], r10

    mov rdi, r8
    xor esi, esi
    xor edx, edx
    call hq_siftup
    ERR_M1 .fail_ret

    mov rax, [rbp - HPP_RET]
    leave
    ret

.ret_item:
    mov rax, [rbp - HPP_ITEM]
    INCREF_V rax, rcx
    leave
    ret
.fail_ret:
    mov rax, [rbp - HPP_RET]
    DECREF_V rax, rcx
    jmp .fail
.empty:
    FAIL exc_IndexError_type, "index out of range", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heappushpop_fn

;; ============================================================================
;; hq_heapify_common(rdi = heap Value, esi = is_max) -> None or 0
;; Shared implementation of heapify and _heapify_max.
;; ============================================================================
HY_HEAP   equ 8
HY_ISMAX  equ 16
HY_IDX    equ 24
HY_FRAME  equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hq_heapify_common, HY_FRAME
    mov [rbp - HY_ISMAX], rsi
    call hq_check_list
    ERR_NULL .fail
    mov [rbp - HY_HEAP], rax

    mov rcx, [rax + PyListObject.ob_size]
    shr rcx, 1
    dec rcx
    mov [rbp - HY_IDX], rcx
.loop:
    mov rsi, [rbp - HY_IDX]
    test rsi, rsi
    js .done
    mov rdi, [rbp - HY_HEAP]
    mov rdx, [rbp - HY_ISMAX]
    call hq_siftup
    ERR_M1 .fail
    dec qword [rbp - HY_IDX]
    jmp .loop

.done:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heapify_common

;; ============================================================================
;; hq_heapify_fn(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
DEF_FUNC_LOCAL hq_heapify_fn
    NO_KEYWORDS_RET "heapify() takes no keyword arguments", .fail
    mov rdi, [rdi]
    xor esi, esi
    call hq_heapify_common
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heapify_fn

;; ============================================================================
;; hq_heapify_max_fn(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
DEF_FUNC_LOCAL hq_heapify_max_fn
    NO_KEYWORDS_RET "_heapify_max() takes no keyword arguments", .fail
    mov rdi, [rdi]
    mov esi, 1
    call hq_heapify_common
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC hq_heapify_max_fn

;; ============================================================================
;; hq_add_fn(rdi = dict, rsi = name cstr, rdx = fn, ecx = min, r8d = max) -> void
;; ============================================================================
HAF_DICT  equ 8
HAF_NAME  equ 16
HAF_KEY   equ 24
HAF_VAL   equ 32
HAF_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hq_add_fn, HAF_FRAME
    mov [rbp - HAF_DICT], rdi
    mov [rbp - HAF_NAME], rsi
    mov rdi, rdx
    mov edx, ecx
    mov ecx, r8d
    call builtin_func_new_checked
    mov [rbp - HAF_VAL], rax
    mov rdi, [rbp - HAF_NAME]
    call str_from_cstr_heap
    mov [rbp - HAF_KEY], rax
    mov rdi, [rbp - HAF_DICT]
    mov rsi, rax
    mov rdx, [rbp - HAF_VAL]
    call dict_set_str
    mov rdi, [rbp - HAF_KEY]
    call obj_decref
    mov rdi, [rbp - HAF_VAL]
    call obj_decref
    leave
    ret
END_FUNC hq_add_fn

;; ============================================================================
;; heapq_module_create() -> PyModuleObject* (_heapq)
;; ============================================================================
HMC_KEY   equ 8
HMC_VAL   equ 16
HMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global heapq_module_create
DEF_FUNC heapq_module_create, HMC_FRAME
    push rbx
    push r12

    call dict_new
    mov r12, rax

    mov rdi, r12
    lea rsi, [rel hq_n_heappush]
    lea rdx, [rel hq_heappush_fn]
    mov ecx, 2
    mov r8d, 2
    call hq_add_fn

    mov rdi, r12
    lea rsi, [rel hq_n_heappop]
    lea rdx, [rel hq_heappop_fn]
    mov ecx, 1
    mov r8d, 1
    call hq_add_fn

    mov rdi, r12
    lea rsi, [rel hq_n_heapify]
    lea rdx, [rel hq_heapify_fn]
    mov ecx, 1
    mov r8d, 1
    call hq_add_fn

    mov rdi, r12
    lea rsi, [rel hq_n_heapreplace]
    lea rdx, [rel hq_heapreplace_fn]
    mov ecx, 2
    mov r8d, 2
    call hq_add_fn

    mov rdi, r12
    lea rsi, [rel hq_n_heappushpop]
    lea rdx, [rel hq_heappushpop_fn]
    mov ecx, 2
    mov r8d, 2
    call hq_add_fn

    mov rdi, r12
    lea rsi, [rel hq_n_heapify_max]
    lea rdx, [rel hq_heapify_max_fn]
    mov ecx, 1
    mov r8d, 1
    call hq_add_fn

    mov rdi, r12
    lea rsi, [rel hq_n_heappop_max]
    lea rdx, [rel hq_heappop_max_fn]
    mov ecx, 1
    mov r8d, 1
    call hq_add_fn

    mov rdi, r12
    lea rsi, [rel hq_n_heapreplace_max]
    lea rdx, [rel hq_heapreplace_max_fn]
    mov ecx, 2
    mov r8d, 2
    call hq_add_fn

    ; __about__
    lea rdi, [rel hq_n_about]
    call str_from_cstr_heap
    mov [rbp - HMC_KEY], rax
    lea rdi, [rel hq_about_str]
    call str_from_cstr_heap
    mov [rbp - HMC_VAL], rax
    mov rdi, r12
    mov rsi, [rbp - HMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - HMC_KEY]
    call obj_decref
    mov rdi, [rbp - HMC_VAL]
    call obj_decref

    lea rdi, [rel hq_n_module]
    call str_from_cstr_heap
    mov [rbp - HMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - HMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC heapq_module_create

section .rodata
hq_n_module:          db "_heapq", 0
hq_n_heappush:        db "heappush", 0
hq_n_heappop:         db "heappop", 0
hq_n_heapify:         db "heapify", 0
hq_n_heapreplace:     db "heapreplace", 0
hq_n_heappushpop:     db "heappushpop", 0
hq_n_heapify_max:     db "_heapify_max", 0
hq_n_heappop_max:     db "_heappop_max", 0
hq_n_heapreplace_max: db "_heapreplace_max", 0
hq_n_about:           db "__about__", 0
hq_about_str:         db "Heap queues", 10, 0
