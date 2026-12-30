; subclasses.asm - the direct-subclass side table behind type.__subclasses__
;
; A class does not carry a list of its subclasses.  Giving it one would mean a
; new field in PyTypeObject and an edit to every static type table in the
; tree, so the links live in a side table keyed by the base's address -- the
; shape _weakref already uses, and for the same reason.  The table is empty
; until the first class is built, and obj_dealloc's check against it is one
; compare with a counter.
;
; The entries are BORROWED, which is what CPython's weak-referenced
; tp_subclasses amounts to: a class is recorded when it is created and removed
; when it is freed, so the list only ever holds live classes.
;
; Borrowed is why the entries are NOT in a Python list.  Two things go wrong
; if they are, and both were seen:
;
;   - list_append takes a reference, so every class became immortal;
;   - and giving it back is not enough, because a list is GC-visible.  The
;     collector walks it from the table -- which is a root -- reaches the
;     class and marks it alive.  A borrowed pointer inside a tracked container
;     reachable from a root is not borrowed as far as the collector is
;     concerned.
;   - and a list DEALLOCATES its items, so dropping the list released classes
;     it never owned.
;
; So each base's subclasses live in a SubList: an ap_malloc'd header and a
; plain array of PyTypeObject*, outside the object system entirely.  The dict
; holds its address as an int immediate, which owns nothing and is not
; traversed.

%include "macros.inc"
%include "object.inc"
%include "value.inc"


extern dict_get_str
extern dict_set_str
extern dict_new
extern dict_del
extern list_new
extern obj_try_incref
extern ap_malloc
extern ap_realloc
extern ap_free
extern v_int_bias
extern set_exception
extern exc_TypeError_type
extern type_check_is_class

; SubList lives in object.inc, with every other struct.

; Each SubList.items entry is 16 bytes:
;   +0  PyTypeObject* cls       (borrowed)
;   +8  int64_t       interp_id (-1 for static builtin types visible in every
;                                interpreter, or InterpState.id for heap types)
SUBLIST_INITIAL equ 4
SUBLIST_ENT     equ 16

section .bss
alignb 64
subclass_lock:   resd 1
alignb 8
subclass_table:  resq 1      ; base address (an int Value) -> SubList address
global subclass_live
subclass_live:   resq 1      ; the table's size, so obj_dealloc can skip with
                             ; one compare

section .text

;; ============================================================================
;; subclass_reset_after_fork() -> nothing
;; Reset subclass_lock in a forked child.
;; ============================================================================
global subclass_reset_after_fork
DEF_FUNC_BARE subclass_reset_after_fork
    mov dword [rel subclass_lock], 0
    ret
END_FUNC subclass_reset_after_fork

;; ============================================================================
;; subclass_clear_interp() -> void
;; Strip all entries owned by the current subinterpreter from subclass_table.
;; ============================================================================
SCI_IDX   equ 8
SCI_ID    equ 16
SCI_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
global subclass_clear_interp
DEF_FUNC subclass_clear_interp, SCI_FRAME
    push rbx
    push r12
    INTERP_GET rax, id
    test rax, rax
    jz .done
    mov [rbp - SCI_ID], rax
    cmp qword [rel subclass_live], 0
    je .done
    RT_LOCK_GATED subclass_lock
    mov rbx, [rel subclass_table]
    test rbx, rbx
    jz .unlock
    mov qword [rbp - SCI_IDX], 0
.slot:
    mov rcx, [rbp - SCI_IDX]
    cmp rcx, [rbx + PyDictObject.capacity]
    jge .unlock
    mov rax, [rbx + PyDictObject.entries]
    imul rdx, rcx, DICT_ENTRY_SIZE
    lea rax, [rax + rdx]
    inc qword [rbp - SCI_IDX]
    ENTRY_CLASSIFY rax, .slot, .slot
    mov r12, [rax + DictEntry.value]
    sub r12, [rel v_int_bias]
    mov rcx, [r12 + SubList.count]
    mov rdx, [r12 + SubList.items]
    xor r8d, r8d                ; read idx
    xor r9d, r9d                ; write idx
    mov r10, [rbp - SCI_ID]
.filter:
    cmp r8, rcx
    jae .filter_done
    mov r11, r8
    shl r11, 4
    cmp [rdx + r11 + 8], r10
    je .filter_next
    cmp r9, r8
    je .filter_keep
    mov rax, [rdx + r11]
    mov rdi, r9
    shl rdi, 4
    mov [rdx + rdi], rax
    mov rax, [rdx + r11 + 8]
    mov [rdx + rdi + 8], rax
.filter_keep:
    inc r9
.filter_next:
    inc r8
    jmp .filter
.filter_done:
    mov [r12 + SubList.count], r9
    jmp .slot
.unlock:
    RT_UNLOCK_GATED subclass_lock
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC subclass_clear_interp

;; ============================================================================
;; sub_table_refresh() -> void (keeps subclass_live equal to table size)
;; ============================================================================
DEF_FUNC_LOCAL sub_table_refresh
    mov rax, [rel subclass_table]
    test rax, rax
    jz .empty
    mov rax, [rax + PyDictObject.ob_size]
    mov [rel subclass_live], rax
    leave
    ret
.empty:
    mov qword [rel subclass_live], 0
    leave
    ret
END_FUNC sub_table_refresh

;; ============================================================================
;; sub_list_for_type(rdi = a base type) -> rax = its SubList, or 0
;;
;; _abc_subclasscheck reads it directly for step 6, which is why it is global.
;; ============================================================================
DEF_FUNC_LOCAL sub_list_for_type, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rel subclass_table]
    test rax, rax
    jz .none
    mov rdi, rax
    mov rsi, rbx
    add rsi, [rel v_int_bias]   ; a user address always fits an int immediate
    call dict_get_str
    test rax, rax
    jz .none
    sub rax, [rel v_int_bias]   ; the SubList address, stored the same way
    pop rbx
    leave
    ret
.none:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sub_list_for_type

;; ============================================================================
;; sub_list_add(rdi = a base type, rsi = the subclass) -> void
;;
;; Records one edge.  The entry is BORROWED -- no INCREF -- which is what
;; makes __subclasses__ report live classes only, and what the SubList exists
;; for: see the header.
;; ============================================================================
SLA_BASE  equ 8
SLA_SUB   equ 16
SLA_LIST  equ 24
SLA_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sub_list_add, SLA_FRAME
    mov [rbp - SLA_BASE], rdi
    mov [rbp - SLA_SUB], rsi

    call sub_list_for_type
    test rax, rax
    jnz .sla_have

    ; First subclass for this base: a SubList, and a table entry pointing at
    ; it.  The dict value is an int immediate, so the dict owns nothing here
    ; and the collector has nothing to walk.
    mov edi, SubList_size
    call ap_malloc
    mov [rbp - SLA_LIST], rax
    mov qword [rax + SubList.count], 0
    mov qword [rax + SubList.capacity], SUBLIST_INITIAL
    mov edi, SUBLIST_INITIAL * SUBLIST_ENT
    call ap_malloc
    mov rcx, [rbp - SLA_LIST]
    mov [rcx + SubList.items], rax

    mov rax, [rel subclass_table]
    test rax, rax
    jnz .sla_have_table
    call dict_new
    mov [rel subclass_table], rax
.sla_have_table:
    mov rdi, [rel subclass_table]
    mov rsi, [rbp - SLA_BASE]
    add rsi, [rel v_int_bias]
    mov rdx, [rbp - SLA_LIST]
    add rdx, [rel v_int_bias]
    call dict_set_str
    call sub_table_refresh
    mov rax, [rbp - SLA_LIST]

.sla_have:
    mov [rbp - SLA_LIST], rax
    ; Deduplicate so builtin aliases (e.g. IOError -> OSError) never register twice.
    mov rcx, [rax + SubList.count]
    mov rdx, [rax + SubList.items]
    mov r8, [rbp - SLA_SUB]
    xor r9d, r9d
.sla_dedup:
    cmp r9, rcx
    jge .sla_no_dup
    mov r10, r9
    shl r10, 4
    cmp [rdx + r10], r8
    je .sla_done
    inc r9
    jmp .sla_dedup
.sla_no_dup:
    cmp rcx, [rax + SubList.capacity]
    jl .sla_store
    ; A class with thousands of direct subclasses is not a shape worth tuning
    ; for, so doubling is the whole policy.
    shl qword [rax + SubList.capacity], 1
    mov rsi, [rax + SubList.capacity]
    shl rsi, 4
    mov rdi, [rax + SubList.items]
    call ap_realloc
    mov rcx, [rbp - SLA_LIST]
    mov [rcx + SubList.items], rax
.sla_store:
    mov rax, [rbp - SLA_LIST]
    mov rcx, [rax + SubList.count]
    mov rdx, [rax + SubList.items]
    mov r8, [rbp - SLA_SUB]
    mov r10, -1                 ; static builtin type: visible in all interpreters
    test qword [r8 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .sla_put
    INTERP_GET r10, id
.sla_put:
    shl rcx, 4
    mov [rdx + rcx], r8         ; borrowed, by design
    mov [rdx + rcx + 8], r10    ; owning interp_id (or -1)
    inc qword [rax + SubList.count]
.sla_done:
    leave
    ret
END_FUNC sub_list_add

;; ============================================================================
;; subclass_register_builtins(rdi = builtins_dict) -> void
;; Registers every static type -- those in builtins_dict, which brings the
;; exception hierarchy and bool, and unnamed_static_types -- in its base's
;; subclass list, for type.__subclasses__().
;; ============================================================================
SRBU_DICT  equ 8
SRBU_I     equ 16
SRBU_CAP   equ 24
SRBU_FRAME equ 32               ; + 2 pushes = 48, 16-aligned
global subclass_register_builtins
DEF_FUNC subclass_register_builtins, SRBU_FRAME
    push rbx
    push r12
    mov [rbp - SRBU_DICT], rdi
    mov rax, [rdi + PyDictObject.capacity]
    mov [rbp - SRBU_CAP], rax
    mov qword [rbp - SRBU_I], 0
.srbu_loop:
    mov rcx, [rbp - SRBU_I]
    cmp rcx, [rbp - SRBU_CAP]
    jge .srbu_done
    inc qword [rbp - SRBU_I]
    mov rax, [rbp - SRBU_DICT]
    mov rdx, [rax + PyDictObject.entries]
    imul rcx, DICT_ENTRY_SIZE
    cmp qword [rdx + rcx + DictEntry.key], 0
    je .srbu_loop
    mov rbx, [rdx + rcx + DictEntry.value]
    V_TEST_PTR rbx, rax
    ja .srbu_loop
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .srbu_loop
    test dword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .srbu_loop
    extern object_type
    lea r12, [rel object_type]
    cmp rbx, r12
    je .srbu_loop
    mov rax, [rbx + PyTypeObject.tp_base]
    test rax, rax
    jnz .srbu_reg_self
    ; Static type with tp_base == 0 inherits directly from object.
    RT_LOCK_GATED subclass_lock
    mov rdi, r12
    mov rsi, rbx
    call sub_list_add
    RT_UNLOCK_GATED subclass_lock
    jmp .srbu_loop
.srbu_reg_self:
    mov rdi, rbx
    call subclass_register
    jmp .srbu_loop
.srbu_done:
    ; And the ones builtins does not name.
    mov qword [rbp - SRBU_I], 0
.srbu_unnamed:
    mov rcx, [rbp - SRBU_I]
    lea rax, [rel unnamed_static_types]
    mov rbx, [rax + rcx*8]
    test rbx, rbx
    jz .srbu_unnamed_done
    inc qword [rbp - SRBU_I]
    mov rdi, [rbx + PyTypeObject.tp_base]
    test rdi, rdi
    jnz .srbu_have_base
    lea rdi, [rel object_type]
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jz .srbu_have_base
    extern tuple_type
    lea rdi, [rel tuple_type]   ; a structseq, whose tp_base comes later
.srbu_have_base:
    RT_LOCK_GATED subclass_lock
    mov rsi, rbx
    call sub_list_add
    RT_UNLOCK_GATED subclass_lock
    jmp .srbu_unnamed
.srbu_unnamed_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC subclass_register_builtins

section .rodata
align 8
; The static types CPython readies at start-up that builtins does not name.
unnamed_static_types:
    extern func_type
    dq func_type
    extern builtin_func_type
    dq builtin_func_type
    extern builtin_method_type
    dq builtin_method_type
    extern method_type
    dq method_type
    extern gen_type
    dq gen_type
    extern coro_type
    dq coro_type
    extern async_gen_type
    dq async_gen_type
    extern coro_wrapper_type
    dq coro_wrapper_type
    extern async_gen_wrapped_type
    dq async_gen_wrapped_type
    extern async_gen_asend_type
    dq async_gen_asend_type
    extern async_gen_athrow_type
    dq async_gen_athrow_type
    extern anext_awaitable_type
    dq anext_awaitable_type
    extern code_type
    dq code_type
    extern frame_object_type
    dq frame_object_type
    extern traceback_type
    dq traceback_type
    extern cell_type
    dq cell_type
    extern module_type
    dq module_type
    extern namespace_type
    dq namespace_type
    extern none_type
    dq none_type
    extern notimpl_type
    dq notimpl_type
    extern ellipsis_type
    dq ellipsis_type
    extern generic_alias_type
    dq generic_alias_type
    extern ga_iter_type
    dq ga_iter_type
    extern union_type
    dq union_type
    extern mappingproxy_type
    dq mappingproxy_type
    extern method_descriptor_type
    dq method_descriptor_type
    extern wrapper_descriptor_type
    dq wrapper_descriptor_type
    extern method_wrapper_type
    dq method_wrapper_type
    extern classmethod_descriptor_type
    dq classmethod_descriptor_type
    extern member_descr_type
    dq member_descr_type
    extern getset_descr_type
    dq getset_descr_type
    extern list_iter_type
    dq list_iter_type
    extern list_rev_iter_type
    dq list_rev_iter_type
    extern tuple_iter_type
    dq tuple_iter_type
    extern range_iter_type
    dq range_iter_type
    extern longrange_iter_type
    dq longrange_iter_type
    extern set_iter_type
    dq set_iter_type
    extern str_iter_type
    dq str_iter_type
    extern str_ascii_iter_type
    dq str_ascii_iter_type
    extern bytes_iter_type
    dq bytes_iter_type
    extern bytearray_iter_type
    dq bytearray_iter_type
    extern memoryview_iter_type
    dq memoryview_iter_type
    extern mbuf_type
    dq mbuf_type
    extern bufferwrapper_type
    dq bufferwrapper_type
    extern callable_iter_type
    dq callable_iter_type
    extern seq_iter_type
    dq seq_iter_type
    extern array_iter_type
    dq array_iter_type
    extern dict_iter_type
    dq dict_iter_type
    extern dict_value_iter_type
    dq dict_value_iter_type
    extern dict_item_iter_type
    dq dict_item_iter_type
    extern dict_rev_iter_type
    dq dict_rev_iter_type
    extern dict_rev_value_iter_type
    dq dict_rev_value_iter_type
    extern dict_rev_item_iter_type
    dq dict_rev_item_iter_type
    extern ctx_keys_iter_type
    dq ctx_keys_iter_type
    extern ctx_values_iter_type
    dq ctx_values_iter_type
    extern ctx_items_iter_type
    dq ctx_items_iter_type
    extern line_iter_type
    dq line_iter_type
    extern positions_iter_type
    dq positions_iter_type
    extern dict_keys_view_type
    dq dict_keys_view_type
    extern dict_values_view_type
    dq dict_values_view_type
    extern dict_items_view_type
    dq dict_items_view_type
    extern odict_type
    dq odict_type
    extern odict_iter_type
    dq odict_iter_type
    extern weakref_type
    dq weakref_type
    extern proxy_type
    dq proxy_type
    extern callableproxy_type
    dq callableproxy_type
    extern picklebuf_type
    dq picklebuf_type
    extern ste_type
    dq ste_type
    extern version_info_type
    dq version_info_type
    extern flags_type
    dq flags_type
    extern float_info_type
    dq float_info_type
    extern int_info_type
    dq int_info_type
    extern hash_info_type
    dq hash_info_type
    extern thread_info_type
    dq thread_info_type
    extern asyncgen_hooks_type
    dq asyncgen_hooks_type
    extern unraisable_args_type
    dq unraisable_args_type
    dq 0
section .text

;; ============================================================================
;; subclass_register(rdi = the new type) -> void
;;
;; Records it against each of its bases.  Called from type_from_parts once
;; tp_bases is set, and once at start-up for bool -- the one static subclass
;; in the tree, which CPython lists in int.__subclasses__().
;; ============================================================================
SR_TYPE  equ 8
SR_BASES equ 16
SR_IDX   equ 24
SR_FRAME equ 32             ; + 2 pushes = 48, 16-aligned
global subclass_register
DEF_FUNC subclass_register, SR_FRAME
    push rbx
    push r12
    mov [rbp - SR_TYPE], rdi
    RT_LOCK_GATED subclass_lock

    mov rax, [rdi + PyTypeObject.tp_bases]
    test rax, rax
    jnz .sr_have_bases

    ; A static type has no bases tuple, only tp_base.
    mov rdi, [rdi + PyTypeObject.tp_base]
    test rdi, rdi
    jz .sr_done
    mov rsi, [rbp - SR_TYPE]
    call sub_list_add
    jmp .sr_done

.sr_have_bases:
    mov [rbp - SR_BASES], rax
    mov qword [rbp - SR_IDX], 0
.sr_loop:
    mov rax, [rbp - SR_BASES]
    mov rcx, [rbp - SR_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .sr_done
    mov rax, [rax + PyTupleObject.ob_item]
    mov rbx, [rax + rcx*8]      ; the base, as a Value
    inc qword [rbp - SR_IDX]
    V_TEST_PTR rbx, rax
    ja .sr_loop
    mov rdi, rbx
    mov rsi, [rbp - SR_TYPE]
    call sub_list_add
    jmp .sr_loop

.sr_done:
    RT_UNLOCK_GATED subclass_lock
    pop r12
    pop rbx
    leave
    ret
END_FUNC subclass_register

;; ============================================================================
;; subclass_rebind_bases(rdi = cls, rsi = old_bases_tuple_or_0, rdx = new_bases_tuple)
;;   -> void
;; Removes cls from each old base's SubList (preserving cls's own SubList of
;; descendants) and adds cls to each new base's SubList under subclass_lock.
;; ============================================================================
SRB_CLS   equ 8
SRB_OLD   equ 16
SRB_NEW   equ 24
SRB_IDX   equ 32
SRB_FRAME equ 40            ; + 2 pushes = 56 -> use 48 (+2=64, 16-aligned)
SRB_FSIZE equ 48
global subclass_rebind_bases
DEF_FUNC subclass_rebind_bases, SRB_FSIZE
    push rbx
    push r12
    mov [rbp - SRB_CLS], rdi
    mov [rbp - SRB_OLD], rsi
    mov [rbp - SRB_NEW], rdx
    RT_LOCK_GATED subclass_lock

    ; 1. Remove cls from each old base's SubList.
    mov rax, [rbp - SRB_OLD]
    test rax, rax
    jz .srb_add_new
    mov qword [rbp - SRB_IDX], 0
.srb_old_loop:
    mov rax, [rbp - SRB_OLD]
    mov rcx, [rbp - SRB_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .srb_add_new
    inc qword [rbp - SRB_IDX]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    V_TEST_PTR rdi, rax
    ja .srb_old_loop
    call sub_list_for_type
    test rax, rax
    jz .srb_old_loop
    mov r12, rax                ; SubList*
    mov rcx, [r12 + SubList.count]
.srb_rem_scan:
    dec rcx
    js .srb_old_loop
    mov rdx, [r12 + SubList.items]
    mov r10, rcx
    shl r10, 4
    mov r8, [rdx + r10]
    cmp r8, [rbp - SRB_CLS]
    jne .srb_rem_scan
    mov r9, [r12 + SubList.count]
    dec r9
.srb_rem_shift:
    cmp rcx, r9
    jge .srb_rem_shrink
    mov r10, rcx
    shl r10, 4
    mov r8, [rdx + r10 + 16]
    mov [rdx + r10], r8
    mov r8, [rdx + r10 + 24]
    mov [rdx + r10 + 8], r8
    inc rcx
    jmp .srb_rem_shift
.srb_rem_shrink:
    mov [r12 + SubList.count], r9
    jmp .srb_old_loop

.srb_add_new:
    ; 2. Add cls to each new base's SubList (avoiding duplicates).
    mov rax, [rbp - SRB_NEW]
    test rax, rax
    jz .srb_done
    mov qword [rbp - SRB_IDX], 0
.srb_new_loop:
    mov rax, [rbp - SRB_NEW]
    mov rcx, [rbp - SRB_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .srb_done
    inc qword [rbp - SRB_IDX]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rbx, [rax + rcx*8]
    V_TEST_PTR rbx, rax
    ja .srb_new_loop
    mov rdi, rbx
    call sub_list_for_type
    test rax, rax
    jz .srb_do_add
    mov rcx, [rax + SubList.count]
    mov rdx, [rax + SubList.items]
.srb_dup_chk:
    dec rcx
    js .srb_do_add
    mov r10, rcx
    shl r10, 4
    mov r8, [rdx + r10]
    cmp r8, [rbp - SRB_CLS]
    je .srb_new_loop
    jmp .srb_dup_chk
.srb_do_add:
    mov rdi, rbx
    mov rsi, [rbp - SRB_CLS]
    call sub_list_add
    jmp .srb_new_loop

.srb_done:
    RT_UNLOCK_GATED subclass_lock
    pop r12
    pop rbx
    leave
    ret
END_FUNC subclass_rebind_bases

;; ============================================================================
;; subclass_unregister(rdi = a type about to be freed) -> void
;;
;; Out of every list it appears in, and its own list freed if it had one.
;; Called from user_type_dealloc, which is the only thing keeping a freed
;; class out of __subclasses__().
;;
;; It scans the whole table rather than walking the dying class's tp_bases,
;; which would be the obvious thing and does not work: the bases tuple is
;; itself garbage in the same collection, and its items are cleared before
;; this runs -- so the class saw no bases at all, removed itself from
;; nothing, and left a dangling pointer that the next __subclasses__() call
;; increfed and then freed a second time.
;;
;; The scan is over bases-that-have-subclasses, not over all classes, and it
;; only runs for a class that is being freed while the table is non-empty.
;; ============================================================================
SU_TYPE  equ 8
SU_IDX   equ 16
SU_FRAME equ 32             ; + 2 pushes = 48, 16-aligned
global subclass_unregister
DEF_FUNC subclass_unregister, SU_FRAME
    push rbx
    push r12
    mov [rbp - SU_TYPE], rdi

    cmp qword [rel subclass_live], 0
    je .su_ret
    RT_LOCK_GATED subclass_lock
    cmp qword [rel subclass_live], 0
    je .su_done
    mov rbx, [rel subclass_table]
    test rbx, rbx
    jz .su_done

    mov qword [rbp - SU_IDX], 0
.su_slot:
    mov rcx, [rbp - SU_IDX]
    cmp rcx, [rbx + PyDictObject.capacity]
    jge .su_own
    mov rax, [rbx + PyDictObject.entries]
    imul rdx, rcx, DICT_ENTRY_SIZE
    lea rax, [rax + rdx]
    inc qword [rbp - SU_IDX]
    ENTRY_CLASSIFY rax, .su_slot, .su_slot

    mov r12, [rax + DictEntry.value]
    sub r12, [rel v_int_bias]   ; the SubList address
    mov rcx, [r12 + SubList.count]
.su_scan:
    dec rcx
    js .su_slot
    mov rdx, [r12 + SubList.items]
    mov r10, rcx
    shl r10, 4
    mov r8, [rdx + r10]
    cmp r8, [rbp - SU_TYPE]
    jne .su_scan
    ; Shift the tail down over it.  The entries are borrowed, so nothing is
    ; released.  A class appears once per base, so one pass per list is enough.
    mov r9, [r12 + SubList.count]
    dec r9
.su_shift:
    cmp rcx, r9
    jge .su_shrink
    mov rdx, [r12 + SubList.items]
    mov r10, rcx
    shl r10, 4
    mov r8, [rdx + r10 + 16]
    mov [rdx + r10], r8
    mov r8, [rdx + r10 + 24]
    mov [rdx + r10 + 8], r8
    inc rcx
    jmp .su_shift
.su_shrink:
    mov [r12 + SubList.count], r9
    jmp .su_slot

.su_own:
    ; Its own list, if it had one.  Ask first: dict_del RAISES KeyError on a
    ; missing key, and this runs inside a dealloc, where a raise abandons the
    ; C stack in the middle of a collection.  Most classes never have a
    ; subclass and so never have an entry.
    mov rdi, [rbp - SU_TYPE]
    call sub_list_for_type
    test rax, rax
    jz .su_done
    mov r12, rax
    mov rdi, [rel subclass_table]
    mov rsi, [rbp - SU_TYPE]
    add rsi, [rel v_int_bias]
    call dict_del             ; err: an int key in a table of ints, and sub_list_for_type just found it
    mov rdi, [r12 + SubList.items]
    call ap_free
    mov rdi, r12
    call ap_free
    call sub_table_refresh

.su_done:
    RT_UNLOCK_GATED subclass_lock
.su_ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC subclass_unregister

;; ============================================================================
;; sub_list_snapshot(rdi = a base type) -> rax = owned PyListObject* of live
;;   direct subclasses, or 0 when there are none
;;
;; Atomically snapshots the base's SubList under subclass_lock, pinning each
;; still-live subclass via obj_try_incref so dying types waiting in
;; subclass_unregister are skipped rather than resurrected.
;; ============================================================================
SLS_LIST  equ 8
SLS_SUBS  equ 16
SLS_IDX   equ 24
SLS_IID   equ 32
SLS_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
global sub_list_snapshot
DEF_FUNC sub_list_snapshot, SLS_FRAME
    push rbx
    push r12
    cmp qword [rel subclass_live], 0
    je .sls_none
    INTERP_GET rax, id
    mov [rbp - SLS_IID], rax
    RT_LOCK_GATED subclass_lock
    call sub_list_for_type
    test rax, rax
    jz .sls_unlock_none
    mov rcx, [rax + SubList.count]
    test rcx, rcx
    jz .sls_unlock_none
    mov [rbp - SLS_SUBS], rax
    mov rdi, rcx
    extern list_new_untracked
    call list_new_untracked
    mov [rbp - SLS_LIST], rax
    mov qword [rbp - SLS_IDX], 0
    xor ebx, ebx                ; output count
.sls_copy:
    mov rax, [rbp - SLS_SUBS]
    mov rcx, [rbp - SLS_IDX]
    cmp rcx, [rax + SubList.count]
    jge .sls_copy_done
    inc qword [rbp - SLS_IDX]
    mov rdx, [rax + SubList.items]
    shl rcx, 4
    mov r8, [rdx + rcx + 8]     ; owner interp_id (-1 = static/shared)
    cmp r8, -1
    je .sls_vis
    cmp r8, [rbp - SLS_IID]
    jne .sls_copy
.sls_vis:
    mov r12, [rdx + rcx]
    test r12, r12
    jz .sls_copy
    mov rdi, r12
    call obj_try_incref
    test eax, eax
    jz .sls_copy
    mov rax, [rbp - SLS_LIST]
    mov rdx, [rax + PyListObject.ob_item]
    mov [rdx + rbx*8], r12
    inc rbx
    jmp .sls_copy
.sls_copy_done:
    mov rax, [rbp - SLS_LIST]
    mov [rax + PyListObject.ob_size], rbx
    RT_UNLOCK_GATED subclass_lock
    mov rdi, [rbp - SLS_LIST]
    extern gc_track
    call gc_track
    mov rax, [rbp - SLS_LIST]
    pop r12
    pop rbx
    leave
    ret
.sls_unlock_none:
    RT_UNLOCK_GATED subclass_lock
.sls_none:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sub_list_snapshot

;; ============================================================================
;; type_method_subclasses(args, nargs) -> a new list of the direct subclasses
;;
;; type.__subclasses__().  _abc_subclasscheck's step 6 -- "was this registered
;; against a subclass of the ABC rather than against the ABC itself?" -- has no
;; way to ask without it, so issubclass(X, A) answered False for an X
;; registered against a subclass of A.
;; Fails: 0
;; ============================================================================
TMS_LIST  equ 8
TMS_SUBS  equ 16
TMS_IDX   equ 24
TMS_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
global type_method_subclasses
DEF_FUNC type_method_subclasses, TMS_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .tms_args
    mov rbx, [rdi]              ; the class
    mov rdi, rbx
    call type_check_is_class
    test eax, eax
    jz .tms_type

    mov rdi, rbx
    call sub_list_snapshot
    test rax, rax
    jnz .tms_done
    xor edi, edi
    call list_new

.tms_done:
    pop r12
    pop rbx
    leave
    ret

.tms_args:
    SET_EXC exc_TypeError_type, "__subclasses__() takes no arguments"
    jmp .tms_fail
.tms_type:
    SET_EXC exc_TypeError_type, "__subclasses__() requires a type"
.tms_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_method_subclasses
