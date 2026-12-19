; opcodes/store.asm - the handlers that write a name, and the ones that unbind it
;
; STORE_FAST/NAME/GLOBAL/ATTR/DEREF and DELETE_DEREF/FAST/NAME/GLOBAL/ATTR/
; SUBSCR, plus sa_try_specialize, which decides whether a STORE_ATTR site
; earns opcode 240.
;
; Companion to load.asm (which owns loads, the shared attribute protocol, and
; stack shuffles).  The only cross-file helper called here is global
; unbound_local_raise (used by op_delete_fast).
;
; Register convention (callee-saved, preserved across handlers):
;   rbx = bytecode instruction pointer (current position in co_code[])
;   r12 = current frame pointer (PyFrame*)
;   r13 = value stack payload top pointer
;   r14 = free callee-saved scratch for handlers
;   r15 = current ThreadState* (pinned across eval loop)
;
; co_names is accessed via the LOAD_CO_NAMES macro (reads via r15).
; ecx = opcode argument on entry (set by eval_dispatch)
; rbx has already been advanced past the 2-byte instruction word.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
section .text.hot

extern dict_get_index
extern dict_set_steal_v
extern instance_setattr
extern member_descr_type
extern unbound_local_raise
extern opcode_table
extern type_lookup_cached
extern rbt_append_cstr
extern attr_may_be_data_descr

extern obj_decref
extern dict_type
extern raise_exception
extern eval_exception_unwind
extern exc_AttributeError_type
extern exc_TypeError_type
extern exc_NameError_type
extern rt_threaded

section .text.hot

;; --- Named frame-layout constants ---

; op_store_attr: rbp-frame
SA_OBJ    equ 8
SA_VAL    equ 16
SA_NAME   equ 24
SA_DESC   equ 32    ; general descriptor (MRO walk)
SA_EXC    equ 40
SA_ORIGIN equ 48    ; the type the descriptor walk started from
SA_FRAME  equ 56            ; + 0 pushes = 56 (8 mod 16: handler entered aligned)

; op_delete_attr: rbp-frame
DA_NAME   equ 8
DA_OBJ    equ 16
DA_EXC    equ 24            ; the exception pending before the deleter ran
DA_FRAME  equ 40            ; + 0 pushes = 40 (8 mod 16)

; op_delete_subscr: rbp-frame
DS_OBJ    equ 8
DS_KEY    equ 16
DS_RET    equ 24            ; what mp_ass_subscript answered, across the DECREFs
DS_FRAME  equ 40            ; + 0 pushes = 40, which is 8 mod 16: a handler is
                            ;   entered aligned, so its calls want the odd frame

;; ============================================================================
;; op_store_fast(ecx = slot, stack: val ->) -> DISPATCH
;; Store TOS into localsplus[arg].
;;
;; Pops value from stack, stores in fast local slot, XDECREF old value.
;; VPOP does not clobber ecx (it only does sub r13,8 / mov reg,[r13]).
;; ============================================================================
DEF_FUNC_BARE op_store_fast
    ; ecx = arg (slot index)
    VPOP rax                                          ; new value
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]       ; old value
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    DECREF_V_LEAF rdi, r9
    DISPATCH
END_FUNC op_store_fast

;; ============================================================================
;; op_store_name - Store TOS under co_names[arg] in locals or globals dict
;;
;; If frame->locals is not NULL, store there; otherwise store in globals.
;; Uses dict_set(dict, key, value) extern.
;; dict_set signature: dict_set(PyDictObject *dict, PyObject *key, PyObject *value)
;; ============================================================================
DEF_FUNC_BARE op_store_name
    PUBLISH_FRAME
    ; ecx = arg (index into co_names)
    ; Get name string before popping (payload array: 8-byte stride)
    shl ecx, 3
    LOAD_CO_NAMES r8
    mov r8, [r8 + rcx]        ; r8 = name (key) - caller-saved, safe temp
    VPOP r9                   ; r9 = value Value

    ; Determine target dict: locals if present, else globals
    mov rdi, [r12 + PyFrame.locals]
    test rdi, rdi
    jnz .have_dict
    mov rdi, [r12 + PyFrame.globals]
.have_dict:
    ; A class body prepared by a metaclass executes in whatever mapping
    ; __prepare__ returned, and that mapping's __setitem__ is the whole point
    ; of preparing one -- enum's _EnumDict records every member there.  Writing
    ; straight into dict storage skips it, so anything but an exact dict goes
    ; through mp_ass_subscript.
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    jne .mapping_set

    ; dict_set_steal_v(dict, key, owned_value) — steal-on-success; on -1
    ; unwinder releases the popped slot via Rule A (disp_sp before VPOP).
    ; rdi = dict (already set)
    mov rsi, r8                ; rsi = name (key)
    mov rdx, r9                ; rdx = value Value (owned)
    call dict_set_steal_v
    ERR_M1_JUMP
    DISPATCH

.mapping_set:
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .have_dict_plain
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .have_dict_plain
    mov rsi, r8                ; key
    mov rdx, r9                ; value Value
    push r9
    push r9                    ; keep rsp 16-byte aligned
    call rax
    movsxd rax, eax             ; the slot answers 0, or -1 with it raised
    ERR_M1_JUMP
    pop r9
    pop r9
    DECREF_V_VM r9, r10
    DISPATCH

.have_dict_plain:
    ; No mapping protocol at all: fall back to writing the dict directly, which
    ; is what it was before and is right for anything dict-shaped.
    mov rsi, r8
    mov rdx, r9
    call dict_set_steal_v
    ERR_M1_JUMP
    DISPATCH
END_FUNC op_store_name

;; ============================================================================
;; op_store_global(ecx = name_idx, stack: val ->) -> DISPATCH
;; Store TOS under co_names[arg] in globals dict.
;;
;; Same as store_name but always uses globals.
;; ============================================================================
DEF_FUNC_BARE op_store_global
    PUBLISH_FRAME
    ; ecx = arg (index into co_names, payload array: 8-byte stride)
    shl ecx, 3
    LOAD_CO_NAMES r8
    mov r8, [r8 + rcx]        ; r8 = name (key)
    VPOP r9                   ; r9 = value Value

    ; Always store in globals (exact dict fast path, else mp_ass_subscript)
    mov rdi, [r12 + PyFrame.globals]
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    jne .osg_mapping_set
    mov rsi, r8                ; rsi = name (key)
    mov rdx, r9                ; rdx = value Value (owned)
    call dict_set_steal_v
    ERR_M1_JUMP
    DISPATCH
.osg_mapping_set:
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .osg_plain
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .osg_plain
    mov rsi, r8
    mov rdx, r9
    push r9
    push r9
    call rax
    movsxd rax, eax
    ERR_M1_JUMP
    pop r9
    pop r9
    DECREF_V_VM r9, r10
    DISPATCH
.osg_plain:
    mov rsi, r8
    mov rdx, r9
    call dict_set_steal_v
    ERR_M1_JUMP
    DISPATCH
END_FUNC op_store_global

;; ============================================================================
;; op_store_attr(ecx = name_idx, stack: val, obj ->) -> DISPATCH
;; Store TOS-1 as attribute of TOS.
;;
;; Python 3.12 STORE_ATTR (opcode 95):
;;   ecx = name index in co_names
;;
;; Stack: ... | value | obj |  (obj=TOS, value=TOS-1)
;; Pops obj, pops value, sets obj.name = value via tp_setattr.
;; DECREF obj and value after the store.
;; Followed by 4 CACHE entries (8 bytes) that must be skipped.
;; ============================================================================
DEF_FUNC op_store_attr, SA_FRAME
    PUBLISH_FRAME
    mov qword [rbp - SA_ORIGIN], 0
    DUNDER_EXC_SAVE [rbp - SA_EXC]

    ; Get name (payload array: 8-byte stride)
    shl ecx, 3
    LOAD_CO_NAMES rax
    mov rax, [rax + rcx]
    mov [rbp - SA_NAME], rax

    ; Pop obj (TOS) and value (TOS-1)
    VPOP rdi
    mov [rbp - SA_OBJ], rdi
    VPOP rax
    mov [rbp - SA_VAL], rax

    ; Non-pointer obj can't have attrs set (SmallInt, Float)
    V_TEST_PTR rdi, rax
    ja .sa_no_setattr

    ; Check for property/descriptor in type dict (walk MRO) before regular setattr.
    ; A class with a custom Python __setattr__ (tp_setattr == slot_tp_setattr)
    ; must run __setattr__ first rather than letting a data descriptor bypass it.
    mov rcx, [rdi + PyObject.ob_type]  ; rcx = type (walks chain)
    extern slot_tp_setattr
    mov rax, [rcx + PyTypeObject.tp_setattr]
    cmp rax, slot_tp_setattr
    je .sa_no_property

    ; ...but only when there is one to find.  This walk cost a dict_get per
    ; MRO entry on EVERY store, and instance_setattr walks the same MRO again
    ; straight afterwards -- five dict operations to put a key in an instance
    ; dict.  The flag is the same one the load side uses, maintained by
    ; type_refresh_attr_flags, and a class with no data descriptor in its MRO
    ; cannot have a property or a __set__ to find here.
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_MRO_HAS_DATA_DESCR
    jz .sa_no_property

.sa_walk_mro:
    ; The same question the load side asks, through the same cache: what does
    ; this class define for this name?  Only reached when the flag above says
    ; there is a data descriptor somewhere in the MRO -- but that flag is
    ; per-CLASS, so one property makes every attribute of the class take this
    ; path, and the walk it replaces ran on every store.
    test rcx, rcx
    jz .sa_no_property
    mov rdi, rcx
    mov rsi, [rbp - SA_NAME]
    call type_lookup_cached     ; rax = owned Value (or 0)
    V_TEST_PTR rax, rdx
    ja .sa_no_property          ; absent or immediate — not a descriptor

.sa_found_in_type:
    mov [rbp - SA_DESC], rax      ; owned ref from type_lookup_cached
    mov rcx, [rax + PyObject.ob_type]
    mov r8, [rcx + PyTypeObject.tp_descr_set]
    test r8, r8
    jz .sa_drop_no_property
    ; Member descriptors and getset descriptors fall through to tp_setattr so
    ; STORE_ATTR_SLOT specialization and layout-getset (__dict__/__weakref__)
    ; handling stay intact.
    IS_TYPE rcx, member_descr_type
    je .sa_drop_no_property
    extern getset_descr_type
    IS_TYPE rcx, getset_descr_type
    je .sa_drop_no_property
    ; Specialize plain 2-arg @property setters (single-threaded, no hooks/profile).
    extern property_type
    IS_TYPE rcx, property_type
    jne .sa_call_descr_set
    cmp byte [rel rt_threaded], 0
    jne .sa_call_descr_set
    extern eval_hook_mask
    cmp qword [rel eval_hook_mask], 0
    jne .sa_call_descr_set
    cmp qword [r15 + ThreadState.sys_profilefunc], 0
    jne .sa_call_descr_set
    mov rdx, [rbp - SA_OBJ]
    mov rdx, [rdx + PyObject.ob_type]
    CMP_SYM qword [rdx + PyTypeObject.tp_setattr], instance_setattr
    jne .sa_call_descr_set
    cmp dword [rdx + PyTypeObject.tp_version], 0
    je .sa_call_descr_set
    mov rdx, [rax + PyPropertyObject.prop_set]
    V_TEST_PTR rdx, rsi
    ja .sa_call_descr_set
    extern func_type
    IS_OBJ_TYPE rdx, func_type
    jne .sa_call_descr_set
    mov rsi, [rdx + PyFuncObject.func_code]
    cmp dword [rsi + PyCodeObject.co_argcount], 2
    jne .sa_call_descr_set
    cmp dword [rsi + PyCodeObject.co_kwonlyargcount], 0
    jne .sa_call_descr_set
    test dword [rsi + PyCodeObject.co_flags], \
         CO_VARARGS | CO_VARKEYWORDS | CO_GENERATOR | CO_COROUTINE | \
         CO_ASYNC_GENERATOR
    jnz .sa_call_descr_set
    mov byte [rbx - 2], OP_STORE_ATTR_PROPERTY
.sa_call_descr_set:
    mov rdi, rax
    mov rsi, [rbp - SA_OBJ]
    mov rdx, [rbp - SA_VAL]
    call r8                     ; err: .sa_descr_cleanup checks DUNDER_RAISED
    mov rdi, [rbp - SA_DESC]
    call obj_decref
    jmp .sa_descr_cleanup

.sa_drop_no_property:
    mov rdi, [rbp - SA_DESC]
    call obj_decref
    jmp .sa_no_property

.sa_descr_cleanup:

    ; DECREF value and obj
    mov rdi, [rbp - SA_VAL]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - SA_OBJ]
    DECREF_V_VM rdi, rsi

    ; A descriptor __set__ that raised returns normally, leaving the
    ; exception pending; without this it surfaced later at an unrelated
    ; instruction.  Compared against entry, because current_exception is
    ; already set whenever this runs inside an except block.
    DUNDER_RAISED [rbp - SA_EXC], .sa_propagate
    add rbx, 8
    leave
    DISPATCH

.sa_no_property:
    ; Check tp_setattr
    mov rdi, [rbp - SA_OBJ]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_setattr]
    test rax, rax
    jz .sa_no_setattr

    ; Call tp_setattr(obj, name, value)
    mov rdi, [rbp - SA_OBJ]
    mov rsi, [rbp - SA_NAME]
    mov rdx, [rbp - SA_VAL]
    call rax
    ERR_M1 .sa_stored           ; refused: nothing happened, so nothing to cache

    ; Specialize, now that the store has happened.
    ;
    ; It has to be AFTER rather than before: the first store to an attribute is
    ; the one that creates it, so there is no dense index to cache until this
    ; call has run.  A site whose attribute is created here specializes on its
    ; second execution, which is what `self.x = ...` in __init__ followed by a
    ; loop of `p.x = ...` actually does.
    ;
    ; Nothing here can fail loudly -- every branch out just leaves the site
    ; generic -- so it is written as a straight run of guards.
    mov rdi, [rbp - SA_OBJ]
    mov rsi, [rbp - SA_NAME]
    mov rdx, rbx
    call sa_try_specialize
.sa_stored:

    ; DECREF value and obj
    mov rdi, [rbp - SA_VAL]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - SA_OBJ]
    DECREF_V_VM rdi, rsi

    DUNDER_RAISED [rbp - SA_EXC], .sa_propagate
    add rbx, 8                ; skip 4 CACHE entries
    leave
    DISPATCH

.sa_propagate:
    ; Same shape as op_call's .propagate_exc: the unwinder reads the current
    ; IP from PyFrame.disp_ip, which DISPATCH set, so rbx is not advanced.
    leave
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.sa_no_setattr:
    mov rax, [rbp - SA_NAME]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__class__"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    jz .sa_class_err
    mov rdi, [rbp - SA_OBJ]
    mov rsi, [rbp - SA_NAME]
    extern set_store_refused
    call set_store_refused
    jmp eval_exception_unwind
.sa_class_err:
    mov rdi, [rbp - SA_VAL]
    extern set_class_store_refused
    call set_class_store_refused
    jmp eval_exception_unwind
END_FUNC op_store_attr

;; ============================================================================
;; op_store_deref(ecx = slot, stack: val ->) -> DISPATCH
;; Store TOS into cell at localsplus[arg].
;;
;; Gets cell from localsplus[arg], sets cell.ob_ref = TOS.
;; Ownership transfers from stack to cell (no INCREF needed).
;; DECREFs old cell value.
;; ============================================================================
DEF_FUNC_BARE op_store_deref
    VPOP rax                       ; new Value
    mov rdx, [r12 + PyFrame.localsplus + rcx*8]  ; cell object

    ; Ownership transfers from stack to cell - no INCREF needed
    OBJ_LOCK rdx
    mov rdi, [rdx + PyCellObject.ob_ref]        ; old Value
    mov [rdx + PyCellObject.ob_ref], rax
    OBJ_UNLOCK rdx
    DECREF_V_LEAF rdi, rsi
    DISPATCH
END_FUNC op_store_deref

;; ============================================================================
;; op_delete_deref(ecx = slot) -> DISPATCH
;; Set cell at localsplus[arg] to empty (NULL).
;;
;; DECREFs old value if present.
;; ============================================================================
DEF_FUNC_BARE op_delete_deref
    mov rax, [r12 + PyFrame.localsplus + rcx*8]  ; rax = cell object (payload)
    OBJ_LOCK rax
    mov rdi, [rax + PyCellObject.ob_ref]
    mov qword [rax + PyCellObject.ob_ref], 0
    OBJ_UNLOCK rax
    DECREF_V_LEAF rdi, rsi
    DISPATCH
END_FUNC op_delete_deref

;; ============================================================================
;; op_delete_fast(ecx = slot) -> DISPATCH
;; Delete local variable (set localsplus[arg] = NULL).
;;
;; DECREF old value if present.
;; ============================================================================
DEF_FUNC_BARE op_delete_fast
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]       ; old value
    ; Deleting an unbound local raises UnboundLocalError.
    test rdi, rdi
    jz .dfa_unbound
    mov qword [r12 + PyFrame.localsplus + rcx*8], 0
    DECREF_V_LEAF rdi, rsi
    DISPATCH
.dfa_unbound:
    PUBLISH_FRAME
    mov edi, ecx
    call unbound_local_raise    ; does not return
END_FUNC op_delete_fast

;; ============================================================================
;; op_delete_name(ecx = name_idx) -> DISPATCH
;; Delete name from locals or globals dict.
;; ============================================================================
DEF_FUNC_BARE op_delete_name
    PUBLISH_FRAME
    shl ecx, 3                ; payload array: 8-byte stride
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rcx]      ; name
    ; The frame's locals, and ONLY those when it has some: CPython's
    ; DELETE_NAME is a delete from f_locals and a NameError when it misses.
    ; Falling through to globals meant `class C: del g` deleting a module
    ; global -- silently, and leaving nothing behind to say so.  A frame with
    ; no locals dict of its own is the module case, where the two are the
    ; same mapping anyway.
    mov rdi, [r12 + PyFrame.locals]
    test rdi, rdi
    jz .dn_globals
    ; ...and they need not be a DICT: exec() takes any mapping, and a class
    ; body runs in whatever __prepare__ returned.  dict_del_opt read the
    ; object's header as a hash table.  Anything but an exact dict goes
    ; through mp_ass_subscript with a NULL value, which is how CPython's
    ; PyObject_DelItem spells a delete -- and it is also what makes a custom
    ; mapping's __delitem__ run at all.
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    jne .dn_mapping
    sub rsp, 8                 ; pad: rsp is 16-aligned on entry to a
                               ; handler, so a call needs an even push list
    push rsi
    extern dict_del_opt
    call dict_del_opt
    ERR_M1_JUMP
    pop rsi
    add rsp, 8
    test eax, eax
    jz .dn_ok                  ; found and deleted
    jmp .dn_error

.dn_mapping:
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .dn_error
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .dn_error
    sub rsp, 8
    push rsi
    xor edx, edx               ; a NULL value is a delete
    call rax
    movsxd rax, eax
    ERR_M1_JUMP
    pop rsi
    add rsp, 8
    jmp .dn_ok
.dn_globals:
    mov rdi, [r12 + PyFrame.globals]
    sub rsp, 8                 ; pad: rsp is 16-aligned on entry to a
                               ; handler, so a call needs an even push list
    push rsi
    call dict_del_opt
    ERR_M1_JUMP
    pop rsi
    add rsp, 8
    test eax, eax
    jnz .dn_error
.dn_ok:
    DISPATCH
.dn_error:
    call name_error_raise      ; does not return
END_FUNC op_delete_name

;; ============================================================================
;; op_delete_global(ecx = name_idx) -> DISPATCH
;; Delete name from globals dict.
;; ============================================================================
DEF_FUNC_BARE op_delete_global
    PUBLISH_FRAME
    shl ecx, 3                ; payload array: 8-byte stride
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rcx]      ; name
    mov rdi, [r12 + PyFrame.globals]
    sub rsp, 8                 ; pad: rsp is 16-aligned on entry to a
                               ; handler, so a call needs an even push list
    push rsi
    call dict_del_opt
    ERR_M1_JUMP
    pop rsi
    add rsp, 8
    test eax, eax
    jnz .dg_error
    DISPATCH
.dg_error:
    call name_error_raise      ; does not return
END_FUNC op_delete_global

;; ============================================================================
;; name_error_raise(rsi = the name string) -> does not return
;; "name 'g' is not defined", which is CPython's wording and names the name.
;; ============================================================================
NER_BUF   equ 264
NER_NAME  equ 272
NER_FRAME equ 272           ; + 0 pushes = 272
DEF_FUNC_LOCAL name_error_raise, NER_FRAME
    mov [rbp - NER_NAME], rsi
    mov r8, rsi
    lea rdi, [rbp - NER_BUF]
    lea rsi, [rel ner_buf_open]
    call rbt_append_cstr
    mov rdi, rax
    mov r8, [rbp - NER_NAME]
    test r8, r8
    jz .ner_no_name
    lea rsi, [r8 + PyStrObject.data]
    jmp .ner_have_name
.ner_no_name:
    lea rsi, [rel ner_unknown]
.ner_have_name:
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel ner_close]
    call rbt_append_cstr
    lea rdi, [rel exc_NameError_type]
    lea rsi, [rbp - NER_BUF]
    mov rdx, [rbp - NER_NAME]
    extern exc_raise_name_error
    call exc_raise_name_error
    ud2
END_FUNC name_error_raise

section .rodata
ner_buf_open: db "name '", 0
ner_close:    db "' is not defined", 0
ner_unknown:  db "?", 0
section .text.hot

;; ============================================================================
;; op_delete_attr(ecx = name_idx, stack: obj ->) -> DISPATCH
;; Delete attribute from object.
;;
;; Calls tp_setattr(obj, name, NULL) to delete.
;; Followed by 4 CACHE entries (8 bytes) - WAIT, DELETE_ATTR has no CACHE in 3.12.
;; ============================================================================
DEF_FUNC op_delete_attr, DA_FRAME
    PUBLISH_FRAME

    shl ecx, 3                ; payload array: 8-byte stride
    LOAD_CO_NAMES rax
    mov rax, [rax + rcx]      ; name
    mov [rbp - DA_NAME], rax

    VPOP rdi
    mov [rbp - DA_OBJ], rdi

    ; Non-pointer obj can't have attrs deleted
    V_TEST_PTR rdi, rax
    ja .da_error

    ; Call tp_setattr(obj, name, NULL) to delete attr
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_setattr]
    test rax, rax
    jz .da_error

    mov rdi, [rbp - DA_OBJ]
    mov rsi, [rbp - DA_NAME]
    xor edx, edx               ; value = 0 means delete
    DUNDER_EXC_SAVE [rbp - DA_EXC]
    call rax

    ; DECREF obj
    mov rdi, [rbp - DA_OBJ]
    call obj_decref

    ; A deleter that raised returns normally, leaving the exception pending;
    ; without this `del c.v` swallowed it and it surfaced somewhere else.
    ; Compared against entry, because current_exception is already set
    ; whenever this runs inside an except block.
    DUNDER_RAISED [rbp - DA_EXC], .da_propagate
    leave
    DISPATCH

.da_propagate:
    ; Same shape as .sa_propagate: the unwinder reads the current IP from
    ; PyFrame.disp_ip, which DISPATCH set, so rbx is not advanced.
    leave
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.da_error:
    ; Do not release the object here: VPOP only moved r13, and
    ; eval_exception_unwind restores r13 from PyFrame.disp_sp (published prior
    ; to the pop) and releases the operand on the value stack.
    mov rax, [rbp - DA_NAME]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__class__"
    call ap_strcmp
    test eax, eax
    jz .da_class_err
    mov rdi, [rbp - DA_OBJ]
    mov rsi, [rbp - DA_NAME]
    call set_store_refused
    jmp eval_exception_unwind
.da_class_err:
    RAISE exc_TypeError_type, "can't delete __class__ attribute"
END_FUNC op_delete_attr

;; ============================================================================
;; op_delete_subscr(stack: obj, key ->) -> DISPATCH
;; Delete obj[key].
;;
;; Pops key (TOS), pops obj (TOS1).
;; Calls mp_ass_subscript(obj, key, NULL) to delete.
;; ============================================================================
DEF_FUNC op_delete_subscr, DS_FRAME
    PUBLISH_FRAME

    VPOP rsi                   ; key Value
    VPOP rdi                   ; obj Value
    mov [rbp - DS_OBJ], rdi    ; save obj
    mov [rbp - DS_KEY], rsi    ; save key

    ; Non-pointer obj can't have items deleted
    V_TEST_PTR rdi, rax
    ja .ds_error

    ; Call mp_ass_subscript(obj, key Value, NULL) -- a NULL value means delete
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .ds_error
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .ds_error

    xor edx, edx               ; value = 0 (delete)
    call rax
    movsxd rax, eax
    mov [rbp - DS_RET], rax    ; DECREF_V below clobbers it

    ; DECREF key and obj
    mov rdi, [rbp - DS_KEY]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - DS_OBJ]
    DECREF_V_VM rdi, rsi

    ; Check return value: mp_ass_subscript implementations such as array report
    ; failure via SET_EXC and -1 rather than jumping directly to unwind.
    cmp qword [rbp - DS_RET], 0
    jl .ds_raised

    leave
    DISPATCH

.ds_raised:
    ; Same shape as .da_propagate: DISPATCH saved the stack top from BEFORE
    ; the two operands came off it, and the unwinder cleans up from there --
    ; so jumping without republishing r13 released both a second time.  A
    ; refused `del a[99]` on an array freed the array's own header and printed
    ; `array('[', [1675724320, 32139, 3])`.
    leave
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.ds_error:
    RAISE exc_TypeError_type, "object does not support item deletion"
END_FUNC op_delete_subscr

;; ============================================================================
;; sa_try_specialize(rdi = the object, rsi = the name, rdx = the bytecode IP)
;;   -> nothing
;;
;; Install STORE_ATTR_INSTANCE at the site rdx points into, if the store that
;; just happened was an ordinary write into an instance dict.  Every check that
;; fails simply returns and leaves the site generic.
;;
;; It runs AFTER the store rather than before, because the first store to an
;; attribute is the one that creates it: there is no dense index to cache until
;; tp_setattr has run.  A site specializes on its second execution, which is
;; what `self.x = ...` in __init__ followed by a loop of `p.x = ...` does.
;;
;; The key comparison is the one that matters most.  dict_set keeps the FIRST
;; writer's key object, so an attribute created under a name that is not the
;; interned constant -- setattr(o, "".join(...), 1) -- can never satisfy the
;; handler's pointer guard.  Refusing to install here prevents such a site from
;; specializing and deopting on every execution.
;;
;; A type whose version is zero is never cached.  That is a static type, and
;; its instances have no instance dict to write into.
;; ============================================================================
STS_IP   equ 8
STS_VER  equ 16
STS_TYPE equ 24
STS_FRAME equ 40                    ; 40 + 3 pushes = 64, keeps rsp 16-aligned

; The fourth CACHE word is a backoff counter (cf. CPython's ADAPTIVE_BACKOFF_*)
; preventing sites that cannot hit -- such as STORE_ATTR in __init__ on fresh
; empty instance dicts, where guard 2 always misses -- from thrashing
; specialize/deopt writes into the bytecode buffer on every construction.
STS_BACKOFF equ 6                   ; CACHE[+6], a word; +0 and +4 are in use
STS_BACKOFF_N equ 63                ; executions to skip after a deopt

DEF_FUNC_LOCAL sa_try_specialize, STS_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - STS_IP], rdx
    ; Still backing off from a deopt?  Count down and leave the site alone.
    movzx eax, word [rdx + STS_BACKOFF]
    test eax, eax
    jz .sts_no_backoff
    dec eax
    mov [rdx + STS_BACKOFF], ax
    jmp .sts_out
.sts_no_backoff:
    mov r12, rdi                    ; the object
    mov r13, rsi                    ; the name
    V_TEST_PTR r12, rax
    ja .sts_out

    ; An ordinary instance store: no __setattr__ of the class's own.
    mov rax, [r12 + PyObject.ob_type]
    CMP_SYM qword [rax + PyTypeObject.tp_setattr], instance_setattr
    jne .sts_out

    ; The version the handler will guard on.
    mov [rbp - STS_TYPE], rax
    mov ecx, [rax + PyTypeObject.tp_version]
    test ecx, ecx
    jz .sts_out
    mov [rbp - STS_VER], ecx

    ; Check per-name that nothing in the MRO can outrank the instance dict
    ; (rather than blocking the whole class on TYPE_FLAG_MRO_HAS_DATA_DESCR),
    ; matching the load side.
    ;
    ; A __slots__ member descriptor is a data descriptor too, and refusing it
    ; here is what keeps the handler -- which writes into the instance dict --
    ; away from a name that lives in a slot.
    ;
    ; attr_may_be_data_descr, not attr_is_data_descr: a descriptor's own type
    ; can gain __set__ long after the class holding it was stamped.  Asked
    ; once, at install; the version guard is what keeps the answer true.
    mov rdi, rax
    mov rsi, r13
    call type_lookup_cached         ; rax = owned Value (or 0)
    V_TEST_PTR rax, rdx
    ja .sts_name_free               ; absent or immediate (never a descriptor)
    mov rdi, rax

    mov rcx, [rdi + PyObject.ob_type]
    IS_TYPE rcx, member_descr_type
    je .sts_member

    push rdi
    sub rsp, 8
    call attr_may_be_data_descr
    mov r8d, eax
    add rsp, 8
    pop rdi
    push r8
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop r8
    test r8d, r8d
    jnz .sts_out
    jmp .sts_name_free

.sts_member:
    cmp qword [rdi + PyMemberDescrObject.md_nullable], MD_READONLY
    jae .sts_member_readonly
    mov rax, [rdi + PyMemberDescrObject.md_offset]
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    movsx rdx, ax
    cmp rdx, rax
    jne .sts_out
    jmp .sts_member_check_mt
.sts_member_readonly:
    call obj_decref
    jmp .sts_out
.sts_member_check_mt:
%ifdef NO_THREADED_IC
    cmp byte [rel rt_threaded], 0
    jne .sts_out
%endif
    ; Verify tp_version unchanged since pre-lookup snapshot.
    mov rcx, [rbp - STS_TYPE]
    mov ecx, [rcx + PyTypeObject.tp_version]
    cmp ecx, [rbp - STS_VER]
    jne .sts_out
    extern ic_spec_lock
    RT_LOCK_GATED ic_spec_lock
    mov rcx, [rbp - STS_IP]
    cmp byte [rel rt_threaded], 0
    je .sts_member_write
    cmp dword [rcx], 0
    jne .sts_member_unlock          ; already published in MT: keep immutable
.sts_member_write:
    mov edx, [rbp - STS_VER]
    mov dword [rcx], edx
    mov word [rcx + 4], ax
    mov byte [rcx - 2], OP_STORE_ATTR_SLOT
.sts_member_unlock:
    RT_UNLOCK_GATED ic_spec_lock
    jmp .sts_out

.sts_name_free:
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .sts_out
%else
    jne .sts_name_free_mt
%endif

    LOAD_INST_DICT rbx, r12, .sts_out
    test rbx, rbx
    jz .sts_out

    ; Where the name sits in the dense array.
    mov rdi, rbx
    mov rsi, r13
    xor edx, edx
    call dict_get_index
    ERR_DICT_IDX .sts_out
    test rax, rax
    js .sts_out
    cmp rax, 0xFFFF                 ; the cache field is 16 bits wide
    jae .sts_out
    mov r12, rax                    ; the index

    ; And whether that entry is keyed by the very object co_names holds.
    mov rdx, [rbx + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdx, rax
    cmp r13, [rdx + DictEntry.key]
    jne .sts_out
    cmp qword [rdx + DictEntry.value], 0
    je .sts_out

    ; Install: version, index, then the opcode byte last.
    mov rcx, [rbp - STS_IP]
    mov eax, [rbp - STS_VER]
    mov dword [rcx], eax
    mov word [rcx + 4], r12w
    mov byte [rcx - 2], OP_STORE_ATTR_INSTANCE_VALUE
    jmp .sts_out

%ifndef NO_THREADED_IC
.sts_name_free_mt:
    ; Pin plain instance dict under OBJ_LOCK inst, then look up index+key
    ; atomically via dict_get_with_index.
    OBJ_LOCK r12
    LOAD_INST_DICT rbx, r12, .sts_mt_unlock
    test rbx, rbx
    jz .sts_mt_unlock
    extern dict_type
    lea rax, [rel dict_type]
    cmp [rbx + PyObject.ob_type], rax
    jne .sts_mt_unlock
    INCREF_OBJ rbx, rdx
    OBJ_UNLOCK r12

    mov rdi, rbx
    mov rsi, r13
    extern dict_get_with_index
    call dict_get_with_index        ; rax=val(owned), rdx=idx, rcx=stored key
    test rax, rax
    jz .sts_mt_drop_dict
    xor r8d, r8d
    cmp rdx, 0xFFFF
    jae .sts_mt_drop_val
    cmp rcx, r13
    jne .sts_mt_drop_val
    mov r8d, 1
.sts_mt_drop_val:
    push rdx
    push r8                         ; 2 pushes = 16-aligned
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rdi, rbx
    call obj_decref
    pop r8
    pop rdx
    test r8d, r8d
    jz .sts_out

    ; Verify tp_version unchanged since pre-lookup snapshot.
    mov rax, [rbp - STS_TYPE]
    mov eax, [rax + PyTypeObject.tp_version]
    cmp eax, [rbp - STS_VER]
    jne .sts_out

    extern ic_spec_lock
    RT_LOCK ic_spec_lock
    mov rcx, [rbp - STS_IP]
    cmp dword [rcx], 0
    jne .sts_mt_spec_unlock         ; already published in MT: keep immutable
    mov dword [rcx], eax
    mov word [rcx + 4], dx
    mov byte [rcx - 2], OP_STORE_ATTR_INSTANCE_VALUE
.sts_mt_spec_unlock:
    RT_UNLOCK ic_spec_lock
    jmp .sts_out

.sts_mt_drop_dict:
    mov rdi, rbx
    call obj_decref
    jmp .sts_out
.sts_mt_unlock:
    OBJ_UNLOCK r12
    jmp .sts_out
%endif

.sts_out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sa_try_specialize
