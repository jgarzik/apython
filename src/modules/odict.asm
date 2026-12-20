; odict.asm - native collections.OrderedDict, its iterator, and the slots its
; three views need.
;
; An OrderedDict is a dict with a linked list of nodes beside it, one for each
; key, in the order the keys went in.  od_nodes mirrors the dict's dense entry
; array: od_nodes[i] is the node of the key in entry i.  The dict moves its
; entries only when it rebuilds its tables, which dk_resizes counts, so
; od_sync rebuilds the mirror when that count has moved.
;
; A node holds the key object the dict's own entry holds, so the rebuild and
; the walk of an iterator find an entry by identity and call no __eq__.
;
; The list can still disagree with the dict: dict.__setitem__(od, k, v) adds
; an entry with no node, and dict.__delitem__(od, k) leaves a node with no
; entry.  As in CPython, the first is invisible to iteration and the second is
; a KeyError when iteration reaches it.
;
; The nodes are read and changed under the OrderedDict's OBJ_LOCK.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"
%include "clinic.inc"

extern ap_free
extern ap_malloc
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern buf_call_method_0
extern call_iternext
extern clinic_bind
extern core_publish
extern core_publish_str
extern dict_classmethod_fromkeys
extern dict_clear_all
extern dict_dealloc
extern dict_del
extern dict_del_opt
extern dict_empty_entries
extern dict_empty_indices
extern dict_get
extern dict_len
extern dict_lookup
extern dict_materialize_private
extern dict_method_update
extern dict_new
extern dict_pop_key
extern dict_richcompare
extern dict_sequence_methods
extern dict_set
extern dict_subscript
extern dict_traverse
extern dict_type
extern dict_view_new
extern dict_items_view_type
extern exc_KeyError_type
extern exc_MemoryError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern gc_visit_inst_dict
extern get_iterator
extern getset_descr_new
extern instance_getattr
extern instance_setattr
extern ir_iter_builtin
extern ir_one_tuple
extern ir_reduce_tuple
extern iter_clear_one
extern iter_self
extern iter_traverse_one
extern list_from_iterable
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern obj_repr
extern obj_richcompare_bool
extern odict_items_view_type
extern odict_keys_view_type
extern odict_values_view_type
extern repr_check_active
extern repr_pop
extern repr_push
extern set_key_error
extern dict_set_str
extern str_from_cstr_heap
extern str_intern_cstr
extern str_type
extern str_vformat
extern tuple_new
extern tuple_type
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern val_from_i64

struc PyODictObject
    .dict:          resb PyDictObject_size
    .od_first:      resq 1
    .od_last:       resq 1
    .od_nodes:      resq 1  ; ODictNode *[od_nodes_cap], or 0
    .od_nodes_cap:  resq 1  ; the dict's capacity when od_nodes was built
    .od_resizes:    resq 1  ; its dk_resizes then
    .od_state:      resq 1  ; bumped whenever the list changes
    .od_count:      resq 1  ; nodes in the list
    .od_dict:       resq 1  ; the instance __dict__
endstruc

struc ODictNode
    .key:           resq 1  ; owned
    .hash:          resq 1
    .next:          resq 1
    .prev:          resq 1
endstruc

; it_seq is where PyListIterObject has it, for iter_traverse_one/iter_clear_one.
struc PyODictIterObject
    OB_HEAD
    .it_seq:        resq 1  ; +24  the OrderedDict, or 0 when finished
    .it_node:       resq 1  ; +32  the next node; valid while it_state holds
    .it_state:      resq 1  ; +40
    .it_size:       resq 1  ; +48  ob_size at the start, or -1 once refused
    .it_kind:       resq 1  ; +56  OI_*
endstruc

OI_KEYS     equ 0           ; as PyDictViewObject.dv_kind
OI_VALUES   equ 1
OI_ITEMS    equ 2
OI_REVERSED equ 4

; Branch to %2 unless the pointer or Value in %1 (callee-saved) is an
; OrderedDict.  Calls.
%macro OD_REQUIRE 2
    V_TEST_PTR %1, rax
    ja %2
    IS_OBJ_TYPE %1, odict_type
    je %%ok
    mov rdi, [%1 + PyObject.ob_type]
    lea rsi, [rel odict_type]
    call type_is_subtype
    test eax, eax
    jz %2
%%ok:
%endmacro

section .text

;; ============================================================================
;; od_sync(rdi = od, locked) -> rax = 0
;; Fails: -1?
;;   -- out of memory, with nothing pending
;; Makes od_nodes mirror the dict's entries.  A node whose key the dict no
;; longer holds stays in the list and out of the mirror.
;; ============================================================================
OS_NEW   equ 8
OS_FRAME equ 24             ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL od_sync, OS_FRAME
    push rbx
    mov rax, [rdi + PyDictObject.dk_resizes]
    cmp rax, [rdi + PyODictObject.od_resizes]
    jne .rebuild
    mov rax, [rdi + PyDictObject.capacity]
    cmp rax, [rdi + PyODictObject.od_nodes_cap]
    jne .rebuild
    xor eax, eax
    pop rbx
    leave
    ret
.rebuild:
    mov rbx, rdi
    mov rdi, [rbx + PyDictObject.capacity]
    shl rdi, 3
    call ap_malloc
    test rax, rax
    jz .no_memory
    mov [rbp - OS_NEW], rax
    mov rcx, [rbx + PyDictObject.capacity]
    mov rdi, rax
    xor eax, eax
    rep stosq

    mov rdx, [rbx + PyODictObject.od_first]
.node:
    test rdx, rdx
    jz .placed
    mov rdi, rbx
    mov rsi, rdx
    call od_entry               ; rax = the index, rdx kept
    test rax, rax
    js .next
    mov rcx, [rbp - OS_NEW]
    mov [rcx + rax*8], rdx
.next:
    mov rdx, [rdx + ODictNode.next]
    jmp .node
.placed:
    mov rdi, [rbx + PyODictObject.od_nodes]
    test rdi, rdi
    jz .install
    call ap_free
.install:
    mov rax, [rbp - OS_NEW]
    mov [rbx + PyODictObject.od_nodes], rax
    mov rax, [rbx + PyDictObject.capacity]
    mov [rbx + PyODictObject.od_nodes_cap], rax
    mov rax, [rbx + PyDictObject.dk_resizes]
    mov [rbx + PyODictObject.od_resizes], rax
    xor eax, eax
    pop rbx
    leave
    ret
.no_memory:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC od_sync

;; ============================================================================
;; od_entry(rdi = od, locked; rsi = a node) -> rax = the index of the dict
;;   entry that holds the node's own key, or -1
;; Clobbers rcx, r8-r11; keeps rdx.  Compares by identity.
;; ============================================================================
DEF_FUNC_BARE_LOCAL od_entry
    mov r8, [rsi + ODictNode.hash]
    mov rcx, r8                 ; the perturbation
    mov r9, [rdi + PyDictObject.capacity]
    dec r9
    and r8, r9
    mov r10, [rdi + PyDictObject.dk_indices]
.probe:
    mov rax, [r10 + r8*8]
    cmp rax, DICT_IX_EMPTY
    je .none
    test rax, rax
    js .step                    ; a deleted one
    imul r11, rax, DICT_ENTRY_SIZE
    add r11, [rdi + PyDictObject.entries]
    mov r11, [r11 + DictEntry.key]
    cmp r11, [rsi + ODictNode.key]
    je .found
.step:
    DICT_PROBE_NEXT r8, rcx, r9
    jmp .probe
.none:
    mov rax, -1
.found:
    ret
END_FUNC od_entry

;; ============================================================================
;; od_find(rdi = od, rsi = key Value) -> rax = its node, or 0 for none,
;;   rcx = the index of its dict entry, or -1; edx = 1 and the od LOCKED
;; Fails: 0?
;;   -- edx = 0 with the exception pending and the od not locked
;; ============================================================================
OF_IX    equ 8
OF_FRAME equ 24             ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL od_find, OF_FRAME
    push rbx
    mov rbx, rdi
    call dict_lookup
    cmp rax, -2
    je .raised
    mov [rbp - OF_IX], rax
    test rax, rax
    js .none
    mov rdi, rbx
    call od_sync
    ERR_M1 .no_memory
    mov rcx, [rbp - OF_IX]
    mov rdx, [rbx + PyODictObject.od_nodes]
    mov rax, [rdx + rcx*8]
    test rax, rax
    jz .out
    ; An entry reused behind our back has another key.
    imul rdx, rcx, DICT_ENTRY_SIZE
    add rdx, [rbx + PyDictObject.entries]
    mov rdx, [rdx + DictEntry.key]
    cmp rdx, [rax + ODictNode.key]
    je .out
.none:
    xor eax, eax
    mov rcx, [rbp - OF_IX]
.out:
    mov edx, 1
    pop rbx
    leave
    ret
.no_memory:
    OBJ_UNLOCK rbx
    SET_EXC exc_MemoryError_type, "out of memory"
.raised:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC od_find

;; od_unlink(rdi = od, locked; rsi = node) -> nothing; clobbers rax, rdx
DEF_FUNC_BARE_LOCAL od_unlink
    mov rax, [rsi + ODictNode.next]
    mov rdx, [rsi + ODictNode.prev]
    test rdx, rdx
    jz .first
    mov [rdx + ODictNode.next], rax
    jmp .next
.first:
    mov [rdi + PyODictObject.od_first], rax
.next:
    test rax, rax
    jz .last
    mov [rax + ODictNode.prev], rdx
    jmp .done
.last:
    mov [rdi + PyODictObject.od_last], rdx
.done:
    dec qword [rdi + PyODictObject.od_count]
    inc qword [rdi + PyODictObject.od_state]
    ret
END_FUNC od_unlink

;; od_link_last(rdi = od, locked; rsi = node) -> nothing; clobbers rax
DEF_FUNC_BARE_LOCAL od_link_last
    mov rax, [rdi + PyODictObject.od_last]
    mov [rsi + ODictNode.prev], rax
    mov qword [rsi + ODictNode.next], 0
    mov [rdi + PyODictObject.od_last], rsi
    test rax, rax
    jz .only
    mov [rax + ODictNode.next], rsi
    jmp .done
.only:
    mov [rdi + PyODictObject.od_first], rsi
.done:
    inc qword [rdi + PyODictObject.od_count]
    inc qword [rdi + PyODictObject.od_state]
    ret
END_FUNC od_link_last

;; od_link_first(rdi = od, locked; rsi = node) -> nothing; clobbers rax
DEF_FUNC_BARE_LOCAL od_link_first
    mov rax, [rdi + PyODictObject.od_first]
    mov [rsi + ODictNode.next], rax
    mov qword [rsi + ODictNode.prev], 0
    mov [rdi + PyODictObject.od_first], rsi
    test rax, rax
    jz .only
    mov [rax + ODictNode.prev], rsi
    jmp .done
.only:
    mov [rdi + PyODictObject.od_last], rsi
.done:
    inc qword [rdi + PyODictObject.od_count]
    inc qword [rdi + PyODictObject.od_state]
    ret
END_FUNC od_link_first

;; od_drop_node(rdi = a node no list holds) -> nothing
DEF_FUNC_LOCAL od_drop_node, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ODictNode.key]
    call ap_free
    DECREF_V rbx, rcx
    pop rbx
    leave
    ret
END_FUNC od_drop_node

;; ============================================================================
;; od_set_item(rdi = od, rsi = key Value, rdx = value Value) -> rax = 0
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL od_set_item
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call dict_set
    ERR_M1 .fail
    ; A new key is the last entry, and is this very object.
    OBJ_LOCK rbx
    mov rdi, rbx
    call od_sync
    ERR_M1 .no_memory
    mov rcx, [rbx + PyDictObject.dk_nentries]
    dec rcx
    js .search
    imul rdx, rcx, DICT_ENTRY_SIZE
    add rdx, [rbx + PyDictObject.entries]
    cmp r12, [rdx + DictEntry.key]
    jne .search
    mov rax, [rbx + PyODictObject.od_nodes]
    mov rax, [rax + rcx*8]
    test rax, rax
    jz .new
    cmp r12, [rax + ODictNode.key]
    je .unlock
.new:
    push rcx
    push rdx
    mov edi, ODictNode_size
    call ap_malloc
    pop rdx
    pop rcx
    test rax, rax
    jz .no_memory
    mov r8, [rdx + DictEntry.key]
    mov r9, [rdx + DictEntry.hash]
    INCREF_V r8, rdx
    mov [rax + ODictNode.key], r8
    mov [rax + ODictNode.hash], r9
    mov rdx, [rbx + PyODictObject.od_nodes]
    mov [rdx + rcx*8], rax
    mov rdi, rbx
    mov rsi, rax
    call od_link_last
.unlock:
    OBJ_UNLOCK rbx
.done:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.search:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    mov rsi, r12
    call od_find                ; err: edx tells a failure from no node
    test edx, edx
    jz .fail
    test rax, rax
    jnz .unlock
    test rcx, rcx
    js .unlock                  ; another thread took it out again
    imul rdx, rcx, DICT_ENTRY_SIZE
    add rdx, [rbx + PyDictObject.entries]
    jmp .new
.no_memory:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    mov rsi, r12
    call dict_del_opt           ; err: the MemoryError below replaces it
    SET_EXC exc_MemoryError_type, "out of memory"
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC od_set_item

;; ============================================================================
;; od_take_node(rdi = od, rsi = key Value) -> rax = its node, off the list,
;;   or 0 for none; edx = 1; the od is not locked
;; Fails: 0?
;;   -- edx = 0 with the exception pending
;; ============================================================================
DEF_FUNC_LOCAL od_take_node
    push rbx
    push r12
    mov rbx, rdi
    call od_find                ; err: edx tells a failure from no node
    test edx, edx
    jz .out
    mov r12, rax
    test rax, rax
    jz .unlock
    mov rdx, [rbx + PyODictObject.od_nodes]
    mov qword [rdx + rcx*8], 0
    mov rdi, rbx
    mov rsi, rax
    call od_unlink
.unlock:
    OBJ_UNLOCK rbx
    mov rax, r12
    mov edx, 1
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC od_take_node

;; ============================================================================
;; od_del_item(rdi = od, rsi = key Value) -> rax = 0
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL od_del_item, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    call od_take_node           ; err: edx tells a failure from no node
    test edx, edx
    jz .fail
    mov r13, rax
    mov rdi, rbx
    mov rsi, r12
    call dict_del               ; err: its -1 is this function's own
    mov rbx, rax
    test r13, r13
    jz .out
    mov rdi, r13
    call od_drop_node
.out:
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rbx, -1
    jmp .out
END_FUNC od_del_item

;; odict_ass_subscript(rdi = od, rsi = key, rdx = value or 0) -> rax = 0
;; Fails: -1
DEF_FUNC_BARE odict_ass_subscript       ; lint: exported (a DEF_ dunder names it)
    test rdx, rdx
    jnz od_set_item
    jmp od_del_item
END_FUNC odict_ass_subscript

;; ============================================================================
;; od_pop_key(rdi = od, rsi = key Value, rdx = the default, or 0 for none)
;;   -> rax = the value, owned
;; Fails: 0
;; ============================================================================
OPK_DEFAULT equ 8
OPK_FRAME   equ 8           ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL od_pop_key, OPK_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - OPK_DEFAULT], rdx
    call od_take_node           ; err: edx tells a failure from no node
    test edx, edx
    jz .fail
    test rax, rax
    jz .absent
    mov r13, rax
    mov rdi, rbx
    mov rsi, r12
    call dict_pop_key           ; err: edx tells a miss from a failure
    mov rbx, rax
    mov rdi, r13
    mov r13, rdx
    call od_drop_node
    mov rax, rbx
    test rbx, rbx
    jnz .out
    cmp r13, -2
    je .fail
.absent:
    mov rax, [rbp - OPK_DEFAULT]
    test rax, rax
    jz .key_error
    INCREF_V rax, rcx
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.key_error:
    mov rdi, r12
    call set_key_error
.fail:
    RET_NULL
    jmp .out
END_FUNC od_pop_key

;; od_clear_nodes(rdi = od) -> nothing; empties the list
DEF_FUNC_LOCAL od_clear_nodes, 8        ; + 1 push = 16, 16-aligned
    push rbx
    OBJ_LOCK rdi
    inc qword [rdi + PyODictObject.od_state]
    mov rbx, [rdi + PyODictObject.od_first]
    xor eax, eax
    mov [rdi + PyODictObject.od_first], rax
    mov [rdi + PyODictObject.od_last], rax
    mov [rdi + PyODictObject.od_count], rax
    mov [rdi + PyODictObject.od_nodes_cap], rax
    mov rcx, [rdi + PyODictObject.od_nodes]
    mov [rdi + PyODictObject.od_nodes], rax
    OBJ_UNLOCK rdi
    test rcx, rcx
    jz .loop
    mov rdi, rcx
    call ap_free
.loop:
    test rbx, rbx
    jz .done
    mov rdi, rbx
    mov rbx, [rbx + ODictNode.next]
    call od_drop_node
    jmp .loop
.done:
    pop rbx
    leave
    ret
END_FUNC od_clear_nodes

;; od_clear_all(rdi = od) -> nothing
DEF_FUNC_LOCAL od_clear_all, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dict_clear_all
    mov rdi, rbx
    call od_clear_nodes
    pop rbx
    leave
    ret
END_FUNC od_clear_all

;; ============================================================================
;; odict_clear(rdi = od) -> rax = 0; tp_clear
;; instance_dealloc and instance_clear call it too, for the part of a
;; subclass's instance that is an OrderedDict.  They release the __dict__
;; themselves.
;; ============================================================================
DEF_FUNC_LOCAL odict_clear, 8           ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    IS_OBJ_TYPE rbx, odict_type
    jne .contents
    xor eax, eax
    xchg rax, [rbx + PyODictObject.od_dict]
    test rax, rax
    jz .contents
    mov rdi, rax
    call obj_decref
.contents:
    mov rdi, rbx
    call od_clear_all
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC odict_clear

;; odict_dealloc(rdi = an exact OrderedDict) -> nothing
DEF_FUNC_LOCAL odict_dealloc, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call odict_clear
    mov rdi, rbx
    call dict_dealloc
    pop rbx
    leave
    ret
END_FUNC odict_dealloc

;; odict_traverse(rdi = od, r14 = the visitor) -> nothing
DEF_FUNC_LOCAL odict_traverse
    push rbx
    push r12
    mov rbx, rdi
    IS_OBJ_TYPE rbx, odict_type
    jne .nodes                  ; instance_traverse visits a subclass's
    mov rdi, [rbx + PyODictObject.od_dict]
    call gc_visit_inst_dict
.nodes:
    mov r12, [rbx + PyODictObject.od_first]
.loop:
    test r12, r12
    jz .entries
    mov rdi, [r12 + ODictNode.key]
    mov r12, [r12 + ODictNode.next]
    VISIT_V rdi, rax
    jmp .loop
.entries:
    mov rdi, rbx
    call dict_traverse
    pop r12
    pop rbx
    leave
    ret
END_FUNC odict_traverse

;; ############################################################################
;;                       CONSTRUCTION AND UPDATE
;; ############################################################################

;; od_new() -> rax = an empty exact OrderedDict
;; Fails: 0
DEF_FUNC_LOCAL od_new, 8                ; + 1 push = 16, 16-aligned
    push rbx
    mov edi, PyODictObject_size
    lea rsi, [rel odict_type]
    call gc_alloc
    test rax, rax
    jz .out
    mov rbx, rax
    xor ecx, ecx
    mov edx, PyObject_size
.zero:
    mov [rbx + rdx], rcx
    add edx, 8
    cmp edx, PyODictObject_size
    jb .zero
    ; The shared empty table, as dict_new has it.
    mov qword [rbx + PyDictObject.capacity], 1
    mov dword [rbx + PyDictObject.dk_kind], 1
    lea rax, [rel dict_empty_entries]
    mov [rbx + PyDictObject.entries], rax
    lea rax, [rel dict_empty_indices]
    mov [rbx + PyDictObject.dk_indices], rax
    DICT_STAMP_KEYS_VERSION rbx, rax
    mov rdi, rbx
    call gc_track
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC od_new

;; ============================================================================
;; odict_tp_new(rdi = type, rsi = args, rdx = nargs) -> rax = the OrderedDict
;; Fails: 0
;; The whole construction: only OrderedDict itself is called through this slot.
;; ============================================================================
OTN_ARGS  equ 8
OTN_NARGS equ 16
OTN_KW    equ 24
OTN_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL odict_tp_new, OTN_FRAME
    push rbx
    mov [rbp - OTN_ARGS], rsi
    mov [rbp - OTN_NARGS], rdx
    xor eax, eax
    xchg rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - OTN_KW], rax     ; an allocation may run a finalizer
    call od_new
    ERR_NULL .out
    mov rbx, rax
    mov rax, [rbp - OTN_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, rbx
    mov rsi, [rbp - OTN_ARGS]
    mov rdx, [rbp - OTN_NARGS]
    lea rcx, [rel od_m_init]
    call od_update
    ERR_M1 .drop
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.drop:
    mov rdi, rbx
    call obj_decref
    RET_NULL
    jmp .out
END_FUNC odict_tp_new

;; ============================================================================
;; od_getitem(rdi = object Value, rsi = key Value) -> rax = object[key], owned
;; Fails: 0
;; od_put(rdi = object, rsi = key Value, rdx = value Value) -> rax = 0
;; Fails: -1
;; Through the type's own slots, so a subclass's methods are honoured.
;; ============================================================================
OGI_OBJ   equ 8
OGI_FRAME equ 16            ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL od_getitem, OGI_FRAME
    mov [rbp - OGI_OBJ], rdi
    V_TEST_PTR rdi, rax
    ja .refused
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .refused
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .refused
    call rax                    ; err: its 0 is this function's own
    leave
    ret
.refused:
    mov rdx, [rbp - OGI_OBJ]
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "'%T' object is not subscriptable"
    call exc_format
    leave
    ret
END_FUNC od_getitem

;; od_put(rdi = object, rsi = key Value, rdx = value Value) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL od_put
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, odict_type
    jne .generic
    call od_set_item            ; err: its -1 is this function's own
    leave
    ret
.generic:
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .refused
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .refused
    call rax                    ; err: -1 is checked just below, as 32 bits
    movsxd rax, eax
    ERR_M1 .fail
    xor eax, eax
    leave
    ret
.refused:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "'%T' object does not support item assignment"
    call exc_format
.fail:
    mov rax, -1
    leave
    ret
END_FUNC od_put

;; ============================================================================
;; od_add_pairs(rdi = object, rsi = an iterable of pairs) -> rax = 0
;; Fails: -1
;; ============================================================================
OAP_VAL   equ 8
OAP_KEY   equ 16
OAP_PIT   equ 24            ; the pair's iterator
OAP_PAIR  equ 32
OAP_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL od_add_pairs, OAP_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    call get_iterator
    ERR_NULL .fail
    mov r12, rax
.loop:
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail_iter
    test rax, rax
    jz .done
    mov [rbp - OAP_PAIR], rax
    V_TEST_PTR rax, rcx
    ja .general
    IS_OBJ_TYPE rax, tuple_type
    jne .general
    cmp qword [rax + PyTupleObject.ob_size], 2
    jne .general
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rsi, [rcx]
    mov rdx, [rcx + 8]
    mov rdi, rbx
    call od_put                 ; err: -1 is told once the pair is dropped
    mov [rbp - OAP_VAL], rax
    mov rdi, [rbp - OAP_PAIR]
    call obj_decref
    cmp qword [rbp - OAP_VAL], 0
    je .loop
    jmp .fail_iter

.general:
    xor eax, eax
    mov [rbp - OAP_KEY], rax
    mov [rbp - OAP_VAL], rax
    mov [rbp - OAP_PIT], rax
    mov rdi, [rbp - OAP_PAIR]
    call get_iterator
    ERR_NULL .drop_pair
    mov [rbp - OAP_PIT], rax
    mov rdi, rax
    call call_iternext
    ERR_PENDING .drop_pair
    test rax, rax
    jz .no_key
    mov [rbp - OAP_KEY], rax
    mov rdi, [rbp - OAP_PIT]
    call call_iternext
    ERR_PENDING .drop_pair
    test rax, rax
    jz .no_value
    mov [rbp - OAP_VAL], rax
    mov rdi, [rbp - OAP_PIT]
    call call_iternext
    ERR_PENDING .drop_pair
    test rax, rax
    jnz .extra
    mov rdi, rbx
    mov rsi, [rbp - OAP_KEY]
    mov rdx, [rbp - OAP_VAL]
    call od_put                 ; err: seen below, as the pending exception
    jmp .drop_pair
.extra:
    DECREF_V rax, rcx
    FAIL exc_ValueError_type, "too many values to unpack (expected 2)", .drop_pair
.no_key:
    FAIL exc_ValueError_type, "need more than 0 values to unpack", .drop_pair
.no_value:
    SET_EXC exc_ValueError_type, "need more than 1 value to unpack"
.drop_pair:
    mov rdi, [rbp - OAP_PAIR]
    DECREF_V rdi, rcx
    mov rdi, [rbp - OAP_PIT]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - OAP_KEY]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - OAP_VAL]
    XDECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    je .loop

.fail_iter:
    mov rdi, r12
    call obj_decref
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
.done:
    mov rdi, r12
    call obj_decref
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC od_add_pairs

;; ============================================================================
;; od_optional_method(rdi = object Value, rsi = the name, a C string)
;;   -> rax = what calling it answers, owned, or 0 with nothing pending when
;;      the object has no such attribute
;; Fails: 0?
;; ============================================================================
DEF_FUNC_LOCAL od_optional_method
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 is passed on once the name is dropped
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    test rbx, rbx
    jz .absent
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: its 0 is this function's own
    mov r12, rax
    DECREF_V rbx, rcx
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.absent:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC od_optional_method

;; ============================================================================
;; od_update_from(rdi = object, rsi = a mapping or an iterable of pairs)
;;   -> rax = 0
;; Fails: -1
;; ============================================================================
OUF_KEY   equ 8
OUF_ARG   equ 16
OUF_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL od_update_from, OUF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    V_TEST_PTR r12, rax
    ja .has_keys
    IS_OBJ_TYPE r12, dict_type
    jne .has_keys
    ; A dict gives up its items in one step, so that nothing the stores run
    ; can be caught out by it changing.
    mov rdi, r12
    mov esi, OI_ITEMS
    lea rdx, [rel dict_items_view_type]
    call dict_view_new
    mov r12, rax
    mov rdi, rax
    call list_from_iterable     ; err: checked once the view is dropped
    mov r13, rax
    mov rdi, r12
    call obj_decref
    test r13, r13
    jz .fail
    jmp .pairs_owned

.has_keys:
    mov rdi, r12
    CSTRING rsi, "keys"
    call od_optional_method
    ERR_PENDING .fail
    test rax, rax
    jz .has_items
    mov r13, rax
    mov rdi, rax
    call get_iterator           ; err: checked once the keys are dropped
    mov rdi, r13
    mov r13, rax
    DECREF_V rdi, rcx
    test r13, r13
    jz .fail
.key_loop:
    mov rdi, r13
    call call_iternext
    ERR_PENDING .drop_fail
    test rax, rax
    jz .drop_done
    mov [rbp - OUF_KEY], rax
    mov rdi, r12
    mov rsi, rax
    call od_getitem
    ERR_NULL .drop_key
    mov [rbp - OUF_ARG], rax
    mov rdi, rbx
    mov rsi, [rbp - OUF_KEY]
    mov rdx, rax
    call od_put                 ; err: seen below, as the pending exception
    mov rdi, [rbp - OUF_ARG]
    DECREF_V rdi, rcx
.drop_key:
    mov rdi, [rbp - OUF_KEY]
    DECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    je .key_loop
    jmp .drop_fail

.has_items:
    mov rdi, r12
    CSTRING rsi, "items"
    call od_optional_method
    ERR_PENDING .fail
    test rax, rax
    jz .pairs
    mov r13, rax
.pairs_owned:
    mov rdi, rbx
    mov rsi, r13
    call od_add_pairs
    ERR_M1 .drop_fail
.drop_done:
    DECREF_V r13, rcx
.done:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.pairs:
    mov rdi, rbx
    mov rsi, r12
    call od_add_pairs           ; err: its -1 is this function's own
    jmp .out
.drop_fail:
    DECREF_V r13, rcx
.fail:
    mov rax, -1
    jmp .out
END_FUNC od_update_from

;; ============================================================================
;; od_update(rdi = object, rsi = args without self, rdx = nargs, keyword
;;           values included, rcx = the refusal of a second argument)
;;   -> rax = 0
;; Fails: -1
;; What update() and __init__ do: one mapping or iterable, then the keywords.
;; ============================================================================
OUP_KW    equ 8
OUP_FRAME equ 24            ; + 5 pushes = 64, 16-aligned
DEF_FUNC_LOCAL od_update, OUP_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d              ; keywords
    xor eax, eax
    xchg rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - OUP_KW], rax
    test rax, rax
    jz .positional
    mov r14, [rax + PyTupleObject.ob_size]
    sub r13, r14
.positional:
    cmp r13, 1
    jb .keywords
    ja .too_many
    mov rdi, rbx
    mov rsi, [r12]
    call od_update_from
    ERR_M1 .out
.keywords:
    xor r15d, r15d
.loop:
    cmp r15, r14
    jge .done
    mov rax, [rbp - OUP_KW]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rsi, [rax + r15*8]
    lea rcx, [r13 + r15]
    mov rdx, [r12 + rcx*8]
    inc r15
    mov rdi, rbx
    call od_put
    ERR_M1 .out
    jmp .loop
.done:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.too_many:
    lea rdi, [rel exc_TypeError_type]
    mov rsi, rcx
    mov rdx, r13
    call exc_format
    mov rax, -1
    jmp .out
END_FUNC od_update

%macro DEF_OD_UPDATE 2          ; %1 = the name, %2 = the refusal
DEF_FUNC_LOCAL odict_method_%1
    lea rdx, [rsi - 1]
    lea rsi, [rdi + ARG1]
    mov rdi, [rdi]
    lea rcx, [rel %2]
    call od_update
    ERR_M1 %%fail
    RET_NONE
    leave
    ret
%%fail:
    RET_NULL
    leave
    ret
END_FUNC odict_method_%1
%endmacro
;; odict_method_init(args = (self[, other]), nargs) -> None
;; Fails: 0
DEF_OD_UPDATE init, od_m_init
;; odict_method_update(args = (self[, other]), nargs) -> None
;; Fails: 0
DEF_OD_UPDATE update, od_m_update

;; ############################################################################
;;                       OPERATORS AND REPR
;; ############################################################################

;; ============================================================================
;; odict_or(rdi = left, rsi = right) -> rax = a new object of the type of
;;   whichever is the OrderedDict, the left one first
;; Fails: 0?
;; ============================================================================
OOR_LEFT  equ 8
OOR_FRAME equ 8             ; + 3 pushes = 32, 16-aligned
DEF_FUNC odict_or, OOR_FRAME            ; lint: exported (its slot's dunders)
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    OD_REQUIRE rbx, .right
    mov r13, [rbx + PyObject.ob_type]
    mov rcx, r12
    jmp .have
.right:
    OD_REQUIRE r12, .declined
    mov r13, [r12 + PyObject.ob_type]
    mov rcx, rbx
.have:
    V_TEST_PTR rcx, rax
    ja .declined
    mov rcx, [rcx + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .declined
    mov [rbp - OOR_LEFT], rbx
    mov rdi, r13
    lea rsi, [rbp - OOR_LEFT]
    mov edx, 1
    call obj_call_n
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call od_update_from
    ERR_M1 .drop
    mov rax, rbx
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.drop:
    DECREF_V rbx, rcx
.declined:
    RET_NULL
    jmp .out
END_FUNC odict_or

;; odict_ior(rdi = od, rsi = other) -> rax = it, owned
;; Fails: 0
DEF_FUNC odict_ior, 8                   ; lint: exported (its slot's dunder)
    push rbx
    mov rbx, rdi
    call od_update_from
    ERR_M1 .fail
    INCREF_OBJ rbx, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC odict_ior

;; ============================================================================
;; odict_richcompare(rdi = left, rsi = right, edx = op) -> rax = a bool Value
;; Fails: 0?
;; As dicts, and between two OrderedDicts in the same order too.
;; ============================================================================
ORC_NODEB  equ 8
ORC_STATEA equ 16
ORC_STATEB equ 24
ORC_KEYA   equ 32
ORC_KEYB   equ 40
ORC_FRAME  equ 40           ; + 5 pushes = 80, 16-aligned
DEF_FUNC_LOCAL odict_richcompare, ORC_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    cmp edx, PY_EQ
    je .asked
    cmp edx, PY_NE
    jne .declined
.asked:
    OD_REQUIRE rbx, .declined
    mov rdi, rbx
    mov rsi, r12
    mov edx, r13d
    call dict_richcompare       ; err: 0 is either a failure or a decline
    test rax, rax
    jz .out
    mov r15, rax
    OD_REQUIRE r12, .as_dicts
    xor eax, eax
    CMP_SYM r15, bool_true
    sete al
    xor ecx, ecx
    cmp r13d, PY_EQ
    sete cl
    cmp eax, ecx
    jne .as_dicts               ; the contents already differ

    ; A node is only read under its own lock, after the state has been seen
    ; to be the one the node was found in.
    OBJ_LOCK rbx
    mov rax, [rbx + PyODictObject.od_state]
    mov [rbp - ORC_STATEA], rax
    mov r14, [rbx + PyODictObject.od_first]
    OBJ_UNLOCK rbx
    OBJ_LOCK r12
    mov rax, [r12 + PyODictObject.od_state]
    mov [rbp - ORC_STATEB], rax
    mov r15, [r12 + PyODictObject.od_first]
    OBJ_UNLOCK r12
.loop:
    test r14, r14
    jz .end_a
    test r15, r15
    jz .differ
    OBJ_LOCK rbx
    mov rax, [rbx + PyODictObject.od_state]
    cmp rax, [rbp - ORC_STATEA]
    jne .moved_a
    mov rax, [r14 + ODictNode.key]
    INCREF_V rax, rcx
    mov [rbp - ORC_KEYA], rax
    mov r14, [r14 + ODictNode.next]
    OBJ_UNLOCK rbx
    OBJ_LOCK r12
    mov rax, [r12 + PyODictObject.od_state]
    cmp rax, [rbp - ORC_STATEB]
    jne .moved_b
    mov rax, [r15 + ODictNode.key]
    INCREF_V rax, rcx
    mov [rbp - ORC_KEYB], rax
    mov r15, [r15 + ODictNode.next]
    OBJ_UNLOCK r12
    mov rdi, [rbp - ORC_KEYA]
    mov rsi, [rbp - ORC_KEYB]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 is told from 0 and 1 below
    mov [rbp - ORC_NODEB], rax
    mov rdi, [rbp - ORC_KEYB]
    DECREF_V rdi, rcx
    mov rdi, [rbp - ORC_KEYA]
    DECREF_V rdi, rcx
    cmp dword [rbp - ORC_NODEB], 0
    jl .declined
    mov rax, [rbx + PyODictObject.od_state]
    cmp rax, [rbp - ORC_STATEA]
    jne .mutated
    mov rax, [r12 + PyODictObject.od_state]
    cmp rax, [rbp - ORC_STATEB]
    jne .mutated
    cmp dword [rbp - ORC_NODEB], 0
    je .differ
    jmp .loop
.end_a:
    test r15, r15
    jnz .differ
    cmp r13d, PY_EQ
    jmp .answer
.differ:
    cmp r13d, PY_NE
.answer:
    lea rax, [rel bool_true]
    lea rcx, [rel bool_false]
    cmovne rax, rcx
    jmp .out
.as_dicts:
    mov rax, r15
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.moved_b:
    OBJ_UNLOCK r12
    mov rdi, [rbp - ORC_KEYA]
    DECREF_V rdi, rcx
    jmp .mutated
.moved_a:
    OBJ_UNLOCK rbx
.mutated:
    SET_EXC exc_RuntimeError_type, "OrderedDict mutated during iteration"
.declined:
    RET_NULL
    jmp .out
END_FUNC odict_richcompare

;; ============================================================================
;; odict_repr(rdi = od) -> rax = str: "OrderedDict({'a': 1})"
;; Fails: 0
;; ============================================================================
ORP_NAME  equ 16            ; str_vformat's argument array, two long
ORP_TEXT  equ 8
ORP_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL odict_repr, ORP_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov rsi, [rbx + PyObject.ob_type]
    mov rsi, [rsi + PyTypeObject.tp_name]
    extern arp_short_name
    call arp_short_name
    mov [rbp - ORP_NAME], rsi
    cmp qword [rbx + PyDictObject.ob_size], 0
    je .empty
    mov rdi, rbx
    call repr_check_active
    test eax, eax
    jnz .recursive
    mov rdi, rbx
    call repr_push
    ERR_M1 .fail

    ; The contents as a plain dict, in this one's order.
    call dict_new
    mov r12, rax
    push rbx
    push rax
    mov rdi, rsp
    mov esi, 2
    call dict_method_update     ; err: checked once its arguments are off
    pop rcx
    pop rcx
    ERR_NULL .drop
    mov rdi, r12
    call obj_repr               ; err: checked once the dict is dropped
    mov [rbp - ORP_TEXT], rax
    mov rdi, r12
    call obj_decref
    call repr_pop
    cmp qword [rbp - ORP_TEXT], 0
    je .fail
    CSTRING rdi, "%s(%S)"
    lea rsi, [rbp - ORP_NAME]
    call str_vformat            ; err: no %R, so it cannot fail
    mov rbx, rax
    mov rdi, [rbp - ORP_TEXT]
    call obj_decref
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.empty:
    CSTRING rdi, "%s()"
    lea rsi, [rbp - ORP_NAME]
    call str_vformat            ; err: no %R, so it cannot fail
    jmp .out
.recursive:
    CSTRING rdi, "..."
    call str_from_cstr_heap
    jmp .out
.drop:
    mov rdi, r12
    call obj_decref
    call repr_pop
.fail:
    RET_NULL
    jmp .out
END_FUNC odict_repr

;; ############################################################################
;;                       THE METHODS: (rdi = args, rsi = nargs)
;; ############################################################################

;; odict_method_setitem(args = (self, key, value), nargs) -> None
;; Fails: 0
DEF_FUNC_LOCAL odict_method_setitem
    mov rsi, [rdi + ARG1]
    mov rdx, [rdi + ARG2]
    mov rdi, [rdi]
    call od_set_item
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC odict_method_setitem

;; odict_method_delitem(args = (self, key), nargs) -> None
;; Fails: 0
DEF_FUNC_LOCAL odict_method_delitem
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call od_del_item
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC odict_method_delitem

; Bind a method's arguments after self into out slots at rbp - %2, jumping to
; %3 on a refusal.  Leaves self in rbx, which is saved.
%macro OD_BIND 3                ; %1 = the ClinicSpec, %2 = the lowest slot
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel %1]
    lea rcx, [rbp - %2]
    call clinic_bind
    ERR_M1 %3
%endmacro

;; ============================================================================
;; odict_method_setdefault(args = (self, key, default=None), nargs) -> Value
;; Fails: 0
;; ============================================================================
OMS_DEFAULT equ 8
OMS_KEY     equ 16
OMS_FRAME   equ 24          ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL odict_method_setdefault, OMS_FRAME
    push rbx
    OD_BIND od_s_setdefault, OMS_KEY, .fail
    cmp qword [rbp - OMS_DEFAULT], 0
    jne .have_default
    LOAD_NONE rax
    mov [rbp - OMS_DEFAULT], rax
.have_default:
    IS_OBJ_TYPE rbx, odict_type
    jne .subclass
    mov rdi, rbx
    mov rsi, [rbp - OMS_KEY]
    call dict_get
    ERR_PENDING .fail
    test rax, rax
    jnz .out
    jmp .store
.subclass:
    mov rdi, rbx
    mov rsi, [rbp - OMS_KEY]
    mov rax, [rbx + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    call [rax + PySequenceMethods.sq_contains] ; err: -1 is told from 0 and 1 below
    test eax, eax
    js .fail
    jz .store
    mov rdi, rbx
    mov rsi, [rbp - OMS_KEY]
    call od_getitem             ; err: its 0 is this function's own
    jmp .out
.store:
    mov rdi, rbx
    mov rsi, [rbp - OMS_KEY]
    mov rdx, [rbp - OMS_DEFAULT]
    call od_put
    ERR_M1 .fail
    mov rax, [rbp - OMS_DEFAULT]
    INCREF_V rax, rcx
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC odict_method_setdefault

;; ============================================================================
;; odict_method_pop(args = (self, key[, default]), nargs) -> Value
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL odict_method_pop, OMS_FRAME
    push rbx
    OD_BIND od_s_pop, OMS_KEY, .fail
    mov rdi, rbx
    mov rsi, [rbp - OMS_KEY]
    mov rdx, [rbp - OMS_DEFAULT]
    call od_pop_key             ; err: its 0 is this function's own
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC odict_method_pop

;; ============================================================================
;; od_truth(rdi = a Value, or 0 for True) -> eax = 0 or 1
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL od_truth
    mov eax, 1
    test rdi, rdi
    jz .out
    call obj_is_true            ; err: an exception is looked for just below
    cmp qword [gs:ThreadState.current_exception], 0
    je .out
    mov rax, -1
.out:
    leave
    ret
END_FUNC od_truth

;; ============================================================================
;; odict_method_popitem(args = (self, last=True), nargs) -> (key, value)
;; Fails: 0
;; ============================================================================
OMP_VAL   equ 8
OMP_LAST  equ 16
OMP_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL odict_method_popitem, OMP_FRAME
    push rbx
    push r12
    OD_BIND od_s_popitem, OMP_LAST, .fail
    mov rdi, [rbp - OMP_LAST]
    call od_truth
    ERR_M1 .fail
    OBJ_LOCK rbx
    mov r12, [rbx + PyODictObject.od_first]
    test eax, eax
    jz .have
    mov r12, [rbx + PyODictObject.od_last]
.have:
    test r12, r12
    jz .empty
    mov r12, [r12 + ODictNode.key]
    INCREF_V r12, rcx
    OBJ_UNLOCK rbx
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call od_pop_key
    ERR_NULL .drop_key
    mov [rbp - OMP_VAL], rax
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .drop_both
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], r12
    mov rdx, [rbp - OMP_VAL]
    mov [rcx + 8], rdx
.out:
    pop r12
    pop rbx
    leave
    ret
.empty:
    OBJ_UNLOCK rbx
    FAIL exc_KeyError_type, "dictionary is empty", .fail
.drop_both:
    mov rdi, [rbp - OMP_VAL]
    DECREF_V rdi, rcx
.drop_key:
    DECREF_V r12, rcx
.fail:
    RET_NULL
    jmp .out
END_FUNC odict_method_popitem

;; ============================================================================
;; odict_method_move_to_end(args = (self, key, last=True), nargs) -> None
;; Fails: 0
;; ============================================================================
OMM_LAST  equ 8
OMM_KEY   equ 16
OMM_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL odict_method_move_to_end, OMM_FRAME
    push rbx
    push r12
    OD_BIND od_s_move_to_end, OMM_KEY, .fail
    mov rdi, [rbp - OMM_LAST]
    call od_truth
    ERR_M1 .fail
    mov r12d, eax
    cmp qword [rbx + PyODictObject.od_first], 0
    je .absent
    mov rdi, rbx
    mov rsi, [rbp - OMM_KEY]
    call od_find                ; err: edx tells a failure from no node
    test edx, edx
    jz .fail
    test rax, rax
    jz .absent_locked
    mov rdi, rbx
    mov rsi, rax
    test r12d, r12d
    jz .to_front
    cmp rsi, [rbx + PyODictObject.od_last]
    je .moved
    call od_unlink
    call od_link_last
    jmp .moved
.to_front:
    cmp rsi, [rbx + PyODictObject.od_first]
    je .moved
    call od_unlink
    call od_link_first
.moved:
    OBJ_UNLOCK rbx
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
.absent_locked:
    OBJ_UNLOCK rbx
.absent:
    mov rdi, [rbp - OMM_KEY]
    call set_key_error
.fail:
    RET_NULL
    jmp .out
END_FUNC odict_method_move_to_end

;; odict_method_clear(args = (self,), nargs) -> None
DEF_FUNC_LOCAL odict_method_clear
    mov rdi, [rdi]
    call od_clear_all
    RET_NONE
    leave
    ret
END_FUNC odict_method_clear

;; ============================================================================
;; odict_method_copy(args = (self,), nargs) -> a shallow copy
;; Fails: 0
;; ============================================================================
OMC_PAIR  equ 8
OMC_FRAME equ 8             ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL odict_method_copy, OMC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, [rdi]
    IS_OBJ_TYPE rbx, odict_type
    jne .subclass
    call od_new
    ERR_NULL .out
    mov r12, rax
    mov rdi, rbx
    mov esi, OI_ITEMS
    call od_iter_new
    ERR_NULL .drop
    mov r13, rax
.loop:
    mov rdi, r13
    call odict_iter_next
    ERR_PENDING .drop_iter
    test rax, rax
    jz .copied
    mov [rbp - OMC_PAIR], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rsi, [rcx]
    mov rdx, [rcx + 8]
    mov rdi, r12
    call od_set_item            ; err: seen below, as the pending exception
    jmp .stored

.subclass:
    mov rdi, [rbx + PyObject.ob_type]
    xor esi, esi
    xor edx, edx
    call obj_call_n
    ERR_NULL .out
    mov r12, rax
    mov rdi, rbx
    mov esi, OI_KEYS
    call od_iter_new
    ERR_NULL .drop
    mov r13, rax
.sub_loop:
    mov rdi, r13
    call odict_iter_next
    ERR_PENDING .drop_iter
    test rax, rax
    jz .copied
    push rax                    ; the key
    push rax
    mov [rbp - OMC_PAIR], rax
    mov rdi, rbx
    mov rsi, rax
    call od_getitem             ; err: 0 is looked for below
    mov rsi, [rbp - OMC_PAIR]
    mov [rbp - OMC_PAIR], rax
    test rax, rax
    jz .sub_key
    mov rdi, r12
    mov rdx, rax
    call od_put                 ; err: seen below, as the pending exception
.sub_key:
    pop rdi
    pop rdi
    DECREF_V rdi, rcx
    cmp qword [rbp - OMC_PAIR], 0
    je .drop_iter
    mov rdi, [rbp - OMC_PAIR]
    DECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    je .sub_loop
    jmp .drop_iter

.stored:
    mov rdi, [rbp - OMC_PAIR]
    DECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    je .loop
.drop_iter:
    mov rdi, r13
    call obj_decref
.drop:
    DECREF_V r12, rcx
    RET_NULL
    jmp .out
.copied:
    mov rdi, r13
    call obj_decref
    mov rax, r12
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC odict_method_copy

;; ============================================================================
;; odict_classmethod_fromkeys(args = (cls, iterable, value=None), nargs)
;;   -> a new cls
;; Fails: 0
;; ============================================================================
OCF_VALUE equ 8
OCF_ITER  equ 16
OCF_CLS   equ 24            ; dict_classmethod_fromkeys's argument array
OCF_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL odict_classmethod_fromkeys, OCF_FRAME
    push rbx
    OD_BIND od_s_fromkeys, OCF_ITER, .fail
    mov [rbp - OCF_CLS], rbx
    mov esi, 2
    cmp qword [rbp - OCF_VALUE], 0
    je .call
    mov esi, 3
.call:
    lea rdi, [rbp - OCF_CLS]
    call dict_classmethod_fromkeys ; err: its 0 is this function's own
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC odict_classmethod_fromkeys

;; odict_method_sizeof(args = (self,), nargs) -> the bytes it occupies
DEF_FUNC_LOCAL odict_method_sizeof
    mov rax, [rdi]
    mov rdi, [rax + PyDictObject.capacity]
    imul rdi, rdi, DICT_ENTRY_SIZE + 8
    mov rcx, [rax + PyODictObject.od_nodes_cap]
    lea rdi, [rdi + rcx*8]
    imul rcx, [rax + PyODictObject.od_count], ODictNode_size
    add rdi, rcx
    mov rax, [rax + PyObject.ob_type]
    add rdi, [rax + PyTypeObject.tp_basicsize]
    call val_from_i64
    leave
    ret
END_FUNC odict_method_sizeof

;; ============================================================================
;; odict_method_reduce(args = (self,), nargs)
;;   -> (type, (), state, None, iter(self.items()))
;; Fails: 0
;; ============================================================================
OMR_STATE equ 8
OMR_ITER  equ 16
OMR_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL odict_method_reduce, OMR_FRAME
    push rbx
    push r12
    mov rbx, [rdi]
    mov rdi, rbx
    CSTRING rsi, "__getstate__"
    call buf_call_method_0
    ERR_NULL .fail
    mov [rbp - OMR_STATE], rax
    mov rdi, rbx
    CSTRING rsi, "items"
    call buf_call_method_0
    ERR_NULL .drop_state
    mov r12, rax
    mov rdi, rax
    call get_iterator           ; err: checked once the view is dropped
    mov [rbp - OMR_ITER], rax
    DECREF_V r12, rcx
    cmp qword [rbp - OMR_ITER], 0
    je .drop_state
    xor edi, edi
    call tuple_new
    test rax, rax
    jz .drop_iter
    mov r12, rax
    mov edi, 5
    call tuple_new
    test rax, rax
    jz .drop_args
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbx + PyObject.ob_type]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
    mov [rcx + 8], r12
    mov rdx, [rbp - OMR_STATE]
    mov [rcx + 16], rdx
    LOAD_NONE rdx
    mov [rcx + 24], rdx
    mov rdx, [rbp - OMR_ITER]
    mov [rcx + 32], rdx
.out:
    pop r12
    pop rbx
    leave
    ret
.drop_args:
    mov rdi, r12
    call obj_decref
.drop_iter:
    mov rdi, [rbp - OMR_ITER]
    DECREF_V rdi, rcx
.drop_state:
    mov rdi, [rbp - OMR_STATE]
    DECREF_V rdi, rcx
.fail:
    RET_NULL
    jmp .out
END_FUNC odict_method_reduce

;; ============================================================================
;; od_get_dict(rdi = od) -> rax = its __dict__, made if there is none
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL od_get_dict
    push rbx
    push r12
    mov rbx, rdi
    OBJ_LOCK rbx
    mov r12, [rbx + PyODictObject.od_dict]
    test r12, r12
    jnz .have
    OBJ_UNLOCK rbx
    call dict_new
    mov r12, rax
    mov rdi, rax
    call gc_track
    OBJ_LOCK rbx
    mov rcx, [rbx + PyODictObject.od_dict]
    test rcx, rcx
    jnz .raced
    mov [rbx + PyODictObject.od_dict], r12
.have:
    INCREF_OBJ r12, rcx
    OBJ_UNLOCK rbx
.owned:
    mov rdi, r12
    call dict_materialize_private
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.raced:
    INCREF_OBJ rcx, rax
    OBJ_UNLOCK rbx
    mov rdi, r12
    mov r12, rcx
    call obj_decref
    jmp .owned
END_FUNC od_get_dict

;; od_set_dict(rdi = od, rsi = a dict Value, or 0 to delete) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL od_set_dict
    test rsi, rsi
    jz .delete
    V_TEST_PTR rsi, rax
    ja .refused
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .refused
    INCREF_OBJ rsi, rax
    OBJ_LOCK rdi
    OBJ_LOCK rdi
    xchg rsi, [rdi + PyODictObject.od_dict]
    OBJ_UNLOCK rdi
    OBJ_UNLOCK rdi
    test rsi, rsi
    jz .done
    mov rdi, rsi
    call obj_decref
.done:
    xor eax, eax
    leave
    ret
.delete:
    FAIL exc_TypeError_type, "cannot delete __dict__", .fail
.refused:
    mov rdx, rsi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "__dict__ must be set to a dictionary, not a '%T'"
    call exc_format
.fail:
    mov rax, -1
    leave
    ret
END_FUNC od_set_dict

%macro DEF_OD_VIEW 2            ; %1 = the name, %2 = the kind
DEF_FUNC_LOCAL odict_method_%1
    mov rdi, [rdi]
    mov esi, %2
    lea rdx, [rel odict_%1_view_type]
    call dict_view_new
    leave
    ret
END_FUNC odict_method_%1
%endmacro
;; odict_method_keys(args = (self,), nargs) -> an odict_keys view
DEF_OD_VIEW keys, OI_KEYS
;; odict_method_values(args = (self,), nargs) -> an odict_values view
DEF_OD_VIEW values, OI_VALUES
;; odict_method_items(args = (self,), nargs) -> an odict_items view
DEF_OD_VIEW items, OI_ITEMS

;; ############################################################################
;;                       ITERATION
;; ############################################################################

;; ============================================================================
;; od_iter_new(rdi = od, esi = OI_* kind) -> rax = an odict_iterator
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL od_iter_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, esi
    mov edi, PyODictIterObject_size
    lea rsi, [rel odict_iter_type]
    call gc_alloc
    test rax, rax
    jz .out
    INCREF_OBJ rbx, rcx
    mov [rax + PyODictIterObject.it_seq], rbx
    mov [rax + PyODictIterObject.it_kind], r12
    OBJ_LOCK rbx
    mov rcx, [rbx + PyODictObject.od_first]
    test r12d, OI_REVERSED
    jz .have
    mov rcx, [rbx + PyODictObject.od_last]
.have:
    mov [rax + PyODictIterObject.it_node], rcx
    mov rcx, [rbx + PyODictObject.od_state]
    mov [rax + PyODictIterObject.it_state], rcx
    mov rcx, [rbx + PyDictObject.ob_size]
    mov [rax + PyODictIterObject.it_size], rcx
    OBJ_UNLOCK rbx
    mov rbx, rax
    mov rdi, rax
    call gc_track
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC od_iter_new

;; odict_tp_iter(rdi = od) -> rax = an iterator over its keys
;; Fails: 0
DEF_FUNC_BARE_LOCAL odict_tp_iter
    xor esi, esi
    jmp od_iter_new
END_FUNC odict_tp_iter

;; odict_method_reversed(args = (self,), nargs) -> an iterator from the end
;; Fails: 0
DEF_FUNC_BARE_LOCAL odict_method_reversed
    mov rdi, [rdi]
    mov esi, OI_REVERSED
    jmp od_iter_new
END_FUNC odict_method_reversed

;; odict_view_iter(rdi = an odict view) -> rax = an iterator of its kind
;; Fails: 0
DEF_FUNC_BARE odict_view_iter
    mov rsi, [rdi + PyDictViewObject.dv_kind]
    mov rdi, [rdi + PyDictViewObject.dv_dict]
    jmp od_iter_new
END_FUNC odict_view_iter

;; odict_view_reversed(args = (view,), nargs) -> an iterator from the end
;; Fails: 0
DEF_FUNC_BARE_LOCAL odict_view_reversed
    mov rdi, [rdi]
    mov rsi, [rdi + PyDictViewObject.dv_kind]
    or esi, OI_REVERSED
    mov rdi, [rdi + PyDictViewObject.dv_dict]
    jmp od_iter_new
END_FUNC odict_view_reversed

;; iter_clear_seq(rdi = odict_iterator) -> nothing; ends the iteration, and
;;   of two threads that get here only one drops the reference
DEF_FUNC_LOCAL iter_clear_seq
    xor eax, eax
    xchg rax, [rdi + PyODictIterObject.it_seq]
    test rax, rax
    jz .done
    mov rdi, rax
    call obj_decref
.done:
    leave
    ret
END_FUNC iter_clear_seq

;; ============================================================================
;; odict_iter_next(rdi = odict_iterator) -> rax = the next Value, owned
;; Fails: 0?
;; ============================================================================
OIN_VAL   equ 8
OIN_RES   equ 16
OIN_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL odict_iter_next, OIN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    ; Held across the step: the thread that ends the iteration drops it_seq.
    OBJ_LOCK rbx
    mov r12, [rbx + PyODictIterObject.it_seq]
    test r12, r12
    jz .over
    INCREF_OBJ r12, rax
    OBJ_UNLOCK rbx
    OBJ_LOCK r12
    mov rsi, [rbx + PyODictIterObject.it_node]
    test rsi, rsi
    jz .finished
    mov rax, [rbx + PyODictIterObject.it_state]
    cmp rax, [r12 + PyODictObject.od_state]
    jne .mutated
    mov rax, [rbx + PyODictIterObject.it_size]
    cmp rax, [r12 + PyDictObject.ob_size]
    jne .resized
    mov qword [rbp - OIN_VAL], 0
    ; CPython looks every key up again here, so a key whose __hash__ changes
    ; its mind is a KeyError.  Only a key with Python behind it can.
    mov rcx, [rsi + ODictNode.key]
    V_TEST_PTR rcx, rdx
    ja .steady
    IS_OBJ_TYPE rcx, str_type
    jne .lookup
.steady:
    ; Keys alone need no entry, unless the list and the dict disagree.
    test qword [rbx + PyODictIterObject.it_kind], OI_VALUES | OI_ITEMS
    jnz .entry
    cmp rax, [r12 + PyODictObject.od_count]
    je .key
.entry:
    mov rdi, r12
    call od_entry
    test rax, rax
    js .orphan
    imul rax, rax, DICT_ENTRY_SIZE
    add rax, [r12 + PyDictObject.entries]
    mov rax, [rax + DictEntry.value]
    INCREF_V rax, rcx
    mov [rbp - OIN_VAL], rax
.key:
    mov r13, [rsi + ODictNode.key]
    INCREF_V r13, rcx
.advance:
    mov rax, [rsi + ODictNode.next]
    test qword [rbx + PyODictIterObject.it_kind], OI_REVERSED
    jz .have_next
    mov rax, [rsi + ODictNode.prev]
.have_next:
    mov [rbx + PyODictIterObject.it_node], rax
    OBJ_UNLOCK r12
    mov rax, [rbx + PyODictIterObject.it_kind]
    and eax, OI_VALUES | OI_ITEMS
    jz .key_only
    cmp eax, OI_VALUES
    je .value_only
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .no_tuple
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], r13
    mov rdx, [rbp - OIN_VAL]
    mov [rcx + 8], rdx
.out:
    mov [rbp - OIN_RES], rax
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - OIN_RES]
.return:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.value_only:
    DECREF_V r13, rcx
    mov rax, [rbp - OIN_VAL]
    jmp .out
.key_only:
    mov rdi, [rbp - OIN_VAL]
    XDECREF_V rdi, rcx
    mov rax, r13
    jmp .out
.no_tuple:
    DECREF_V r13, rcx
    mov rdi, [rbp - OIN_VAL]
    DECREF_V rdi, rcx
    jmp .stop

.lookup:
    mov r13, rcx
    INCREF_V r13, rdx
    OBJ_UNLOCK r12
    mov rdi, r12
    mov rsi, r13
    call dict_get
    ERR_PENDING .drop_key
    test rax, rax
    jz .absent
    mov [rbp - OIN_VAL], rax
    OBJ_LOCK r12
    mov rsi, [rbx + PyODictIterObject.it_node]
    mov rax, [rbx + PyODictIterObject.it_state]
    cmp rax, [r12 + PyODictObject.od_state]
    je .advance
    OBJ_UNLOCK r12
    mov rdi, [rbp - OIN_VAL]
    DECREF_V rdi, rcx
    SET_EXC exc_RuntimeError_type, "OrderedDict mutated during iteration"
.drop_key:
    DECREF_V r13, rcx
    jmp .stop

.orphan:
    mov r13, [rsi + ODictNode.key]
    INCREF_V r13, rcx
    OBJ_UNLOCK r12
.absent:
    mov qword [rbx + PyODictIterObject.it_node], 0
    mov rdi, r13
    call set_key_error
    DECREF_V r13, rcx
    jmp .stop
.resized:
    mov qword [rbx + PyODictIterObject.it_size], -1
    OBJ_UNLOCK r12
    FAIL exc_RuntimeError_type, "OrderedDict changed size during iteration", .stop
.mutated:
    OBJ_UNLOCK r12
    mov rdi, rbx
    call iter_clear_seq
    FAIL exc_RuntimeError_type, "OrderedDict mutated during iteration", .stop
.finished:
    OBJ_UNLOCK r12
    mov rdi, rbx
    call iter_clear_seq
.stop:
    RET_NULL
    jmp .out
.over:
    OBJ_UNLOCK rbx
    RET_NULL
    jmp .return
END_FUNC odict_iter_next

;; od_iter_dealloc(rdi = odict_iterator) -> nothing
DEF_FUNC_LOCAL od_iter_dealloc, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, [rbx + PyODictIterObject.it_seq]
    test rdi, rdi
    jz .free
    call obj_decref
.free:
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC od_iter_dealloc

;; ============================================================================
;; od_iter_reduce(args = (self,), nargs) -> (iter, ([what is left],))
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL od_iter_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    ; A second iterator in the same place, so this one does not move.
    mov edi, PyODictIterObject_size
    lea rsi, [rel odict_iter_type]
    call gc_alloc
    test rax, rax
    jz .out
    mov r12, rax
    mov ecx, PyObject_size
    OBJ_LOCK rbx
.copy:
    mov rdx, [rbx + rcx]
    mov [r12 + rcx], rdx
    add ecx, 8
    cmp ecx, PyODictIterObject_size
    jb .copy
    mov rdx, [r12 + PyODictIterObject.it_seq]
    test rdx, rdx
    jz .list
    INCREF_OBJ rdx, rcx
.list:
    OBJ_UNLOCK rbx
    mov rdi, r12
    call gc_track
    mov rdi, r12
    call list_from_iterable     ; err: checked once the iterator is dropped
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    test rbx, rbx
    jz .fail
    mov rdi, rbx
    call ir_one_tuple           ; err: checked just below; the list is taken
    test rax, rax
    jz .fail
    mov r12, rax
    call ir_iter_builtin
    ERR_NULL .drop
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    xor edx, edx
    xor ecx, ecx
    call ir_reduce_tuple        ; err: its 0 is this function's own
    mov r12, rax
    DECREF_V rbx, rcx
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    mov rdi, r12
    call obj_decref
.fail:
    RET_NULL
    jmp .out
END_FUNC od_iter_reduce

%macro OD_FINISH 1
    lea rdi, [rel %1]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
%endmacro

%macro OD_VIEW_DICT 2           ; %1 = the type, %2 = its __iter__
    call dict_new
    mov rbx, rax
    ADD_DUNDER od_n_iter, %2, 1
    ADD_FN_N od_n_reversed, odict_view_reversed, 1, 1
    OD_FINISH %1
%endmacro

;; ============================================================================
;; odict_types_init(rdi = _collectionscore's dict) -> nothing
;; ============================================================================
DEF_FUNC odict_types_init
    push rbx
    push r12
    mov r12, rdi

    call dict_new
    mov rbx, rax
    ADD_FN_NK od_n_init, odict_method_init, 1, -1
    ADD_FN_NK od_n_update, odict_method_update, 1, -1
    ADD_FN_NK od_n_setdefault, odict_method_setdefault, 1, -1
    ADD_FN_NK od_n_pop, odict_method_pop, 1, -1
    ADD_FN_NK od_n_popitem, odict_method_popitem, 1, -1
    ADD_FN_NK od_n_move_to_end, odict_method_move_to_end, 1, -1
    ADD_CLASSMETHOD_NK od_n_fromkeys, odict_classmethod_fromkeys, 1
    ADD_FN_N od_n_setitem, odict_method_setitem, 3, 3
    ADD_FN_N od_n_delitem, odict_method_delitem, 2, 2
    ADD_FN_N od_n_clear, odict_method_clear, 1, 1
    ADD_FN_N od_n_copy, odict_method_copy, 1, 1
    ADD_FN_N od_n_sizeof, odict_method_sizeof, 1, 1
    ADD_FN_N od_n_reduce, odict_method_reduce, 1, 1
    ADD_FN_N od_n_reversed, odict_method_reversed, 1, 1
    ADD_FN_N od_n_keys, odict_method_keys, 1, 1
    ADD_FN_N od_n_values, odict_method_values, 1, 1
    ADD_FN_N od_n_items, odict_method_items, 1, 1
    ADD_DUNDER od_n_iter, odict_method_iter, 1
    ADD_DUNDER od_n_repr, odict_method_repr, 1
    ADD_DUNDER od_n_or, odict_method_or, 2
    ADD_DUNDER od_n_ror, odict_method_ror, 2
    ADD_DUNDER od_n_ior, odict_method_ior, 2
    ADD_DUNDER od_n_eq, odict_method_eq, 2
    ADD_DUNDER od_n_ne, odict_method_ne, 2
    ADD_DUNDER od_n_lt, odict_method_lt, 2
    ADD_DUNDER od_n_le, odict_method_le, 2
    ADD_DUNDER od_n_gt, odict_method_gt, 2
    ADD_DUNDER od_n_ge, odict_method_ge, 2
    lea rdi, [rel od_n_hash]
    LOAD_NONE rsi
    mov rdx, rbx
    call core_publish
    lea rdi, [rel od_n_dict]
    call str_intern_cstr
    push rax
    push rax                    ; the name, until the dict holds it
    lea rdi, [rel od_get_dict]
    lea rsi, [rel od_set_dict]
    mov rdx, rax
    call getset_descr_new
    lea rcx, [rel odict_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rsi, [rsp]
    mov [rsp], rax
    mov rdi, rbx
    mov rdx, rax
    call dict_set_str
    mov rdi, [rsp]
    call obj_decref
    mov rdi, [rsp + 8]
    call obj_decref
    add rsp, 16
    lea rdi, [rel od_n_doc]
    lea rsi, [rel od_doc]
    mov rdx, rbx
    call core_publish_str
    OD_FINISH odict_type
    lea rdi, [rel od_n_OrderedDict]
    lea rsi, [rel odict_type]
    mov rdx, r12
    call core_publish

    call dict_new
    mov rbx, rax
    ADD_DUNDER od_n_iter, odict_iter_method_iter, 1
    ADD_DUNDER od_n_next, odict_iter_method_next, 1
    ADD_FN_N od_n_reduce, od_iter_reduce, 1, 1
    OD_FINISH odict_iter_type

    OD_VIEW_DICT odict_keys_view_type, odict_keys_view_method_iter
    OD_VIEW_DICT odict_values_view_type, odict_values_view_method_iter
    OD_VIEW_DICT odict_items_view_type, odict_items_view_method_iter
    pop r12
    pop rbx
    leave
    ret
END_FUNC odict_types_init

section .data
align 8
odict_num_methods:
    times PyNumberMethods.nb_or / 8 dq 0
    dq odict_or                         ; nb_or
    times (PyNumberMethods.nb_ior - PyNumberMethods.nb_or) / 8 - 1 dq 0
    dq odict_ior                        ; nb_ior
    times (PyNumberMethods_size - PyNumberMethods.nb_ior) / 8 - 1 dq 0

odict_map_methods:
    dq dict_len                         ; mp_length
    dq dict_subscript                   ; mp_subscript
    dq odict_ass_subscript              ; mp_ass_subscript

extern hash_not_implemented
align 8
global odict_type
odict_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq od_tp_name                       ; tp_name
    dq PyODictObject_size               ; tp_basicsize
    dq odict_dealloc                    ; tp_dealloc
    dq odict_repr                       ; tp_repr
    dq odict_repr                       ; tp_str
    dq hash_not_implemented             ; tp_hash
    dq 0                                ; tp_call
    dq instance_getattr                 ; tp_getattr
    dq instance_setattr                 ; tp_setattr
    dq odict_richcompare                ; tp_richcompare
    dq odict_tp_iter                    ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq odict_tp_new                     ; tp_new
    dq odict_num_methods                ; tp_as_number
    dq dict_sequence_methods            ; tp_as_sequence
    dq odict_map_methods                ; tp_as_mapping
    dq dict_type                        ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_DICT_SUBCLASS | TYPE_FLAG_MAPPING ; tp_flags
    dq 0                                ; tp_bases
    dq odict_traverse                   ; tp_traverse
    dq odict_clear                      ; tp_clear
    dq PyODictObject.od_dict            ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

align 8
global odict_iter_type
odict_iter_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq od_iter_tp_name                  ; tp_name
    dq PyODictIterObject_size           ; tp_basicsize
    dq od_iter_dealloc                  ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq iter_self                        ; tp_iter
    dq odict_iter_next                  ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                                ; tp_bases
    dq iter_traverse_one                ; tp_traverse
    dq iter_clear_one                   ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

section .rodata
od_tp_name:           db "collections.OrderedDict", 0
od_iter_tp_name:      db "odict_iterator", 0
od_doc:               db "Dictionary that remembers insertion order", 0
od_m_init:            db "expected at most 1 arguments, got %d", 0
od_m_update:          db "update() takes at most 1 positional argument (%d given)", 0
od_n_init:            db "__init__", 0
od_n_update:          db "update", 0
od_n_setdefault:      db "setdefault", 0
od_n_pop:             db "pop", 0
od_n_popitem:         db "popitem", 0
od_n_move_to_end:     db "move_to_end", 0
od_n_fromkeys:        db "fromkeys", 0
od_n_setitem:         db "__setitem__", 0
od_n_delitem:         db "__delitem__", 0
od_n_clear:           db "clear", 0
od_n_copy:            db "copy", 0
od_n_sizeof:          db "__sizeof__", 0
od_n_reduce:          db "__reduce__", 0
od_n_reversed:        db "__reversed__", 0
od_n_keys:            db "keys", 0
od_n_values:          db "values", 0
od_n_items:           db "items", 0
od_n_iter:            db "__iter__", 0
od_n_repr:            db "__repr__", 0
od_n_eq:              db "__eq__", 0
od_n_ne:              db "__ne__", 0
od_n_lt:              db "__lt__", 0
od_n_le:              db "__le__", 0
od_n_gt:              db "__gt__", 0
od_n_ge:              db "__ge__", 0
od_n_hash:            db "__hash__", 0
od_n_doc:             db "__doc__", 0
od_n_dict:            db "__dict__", 0
od_n_OrderedDict:     db "OrderedDict", 0
od_n_next:            db "__next__", 0
od_n_or:              db "__or__", 0
od_n_ror:             db "__ror__", 0
od_n_ior:             db "__ior__", 0

CLINIC_SPEC od_s_setdefault, "setdefault", 0, 1, 2, 2, "key", "default"
CLINIC_SPEC od_s_pop, "pop", 0, 1, 2, 2, "key", "default"
CLINIC_SPEC od_s_popitem, "popitem", 0, 0, 1, 1, "last"
CLINIC_SPEC od_s_move_to_end, "move_to_end", 0, 1, 2, 2, "key", "last"
CLINIC_SPEC od_s_fromkeys, "fromkeys", 0, 1, 2, 2, "iterable", "value"
