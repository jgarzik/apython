; opcodes/build.asm - Opcode handlers for subscript, build, and iteration opcodes
;
; Register convention (callee-saved, preserved across handlers):
;   rbx = bytecode instruction pointer (current position in co_code[])
;   r12 = current frame pointer (PyFrame*)
;   r13 = value stack payload top pointer
;
; ecx = opcode argument on entry (set by eval_dispatch)
; rbx has already been advanced past the 2-byte instruction word.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
section .text.hot

section .text.hot

extern dict_get
extern dict_set
extern dict_set_steal_v
extern dict_set_steal_kv
extern set_add_steal
extern get_iterator_opt
extern obj_decref
extern obj_is_true
extern raise_exception
extern exc_TypeError_type
extern eval_exception_unwind
extern int_to_i64
extern type_type
extern list_new_filled
extern ap_memcpy
extern list_append_steal
extern dict_new
extern slice_new
extern str_from_cstr_heap
extern range_iter_type
extern list_iter_type
extern dict_type
extern list_type
extern tuple_type
extern opcode_dispatch_table

;; Stack/frame layout constants for handlers.

; op_binary_subscr: 2-operand push layout [rsp+...] (16-byte aligned)
BSUB_KEY   equ 0     ; key Value (pushed last)
BSUB_OBJ   equ 8     ; obj Value
BSUB_SIZE  equ 16

; op_store_subscr: 3-operand push layout [rsp+...] (16-byte aligned with 8B pad)
SSUB_VAL   equ 0     ; value Value (pushed last)
SSUB_KEY   equ 8     ; key Value
SSUB_OBJ   equ 16    ; obj Value
SSUB_SIZE  equ 32

; op_build_slice 2-arg: [rsp+...]
BSL2_STOP  equ 0     ; stop payload
BSL2_START equ 8     ; start payload
BSL2_PTAG  equ 16    ; stop tag
BSL2_STAG  equ 24    ; start tag
BSL2_SIZE  equ 32

; op_build_slice 3-arg: [rsp+...]
BSL3_STEP  equ 0     ; step payload
BSL3_STOP  equ 8     ; stop payload
BSL3_START equ 16    ; start payload
BSL3_EPTAG equ 24    ; step tag
BSL3_PTAG  equ 32    ; stop tag
BSL3_STAG  equ 40    ; start tag
BSL3_SIZE  equ 48

; op_binary_slice: rbp-frame layout [rbp - ...]
BSLC_START equ 8
BSLC_STOP  equ 16
BSLC_OBJ   equ 24
BSLC_SLICE equ 32
BSLC_STAG  equ 40    ; start tag
BSLC_PTAG  equ 48    ; stop tag
BSLC_OTAG  equ 56    ; obj tag
BSLC_FRAME equ 72            ; + 0 pushes = 64, 16-aligned

; op_store_slice: rbp-frame layout [rbp - ...]
SSLC_START equ 8
SSLC_STOP  equ 16
SSLC_OBJ   equ 24
SSLC_VAL   equ 32
SSLC_SLICE equ 40
SSLC_STAG  equ 48    ; start tag
SSLC_PTAG  equ 56    ; stop tag
SSLC_OTAG  equ 64    ; obj tag
SSLC_VTAG  equ 72    ; value tag
SSLC_FRAME equ 88            ; + 0 pushes = 80, 16-aligned

; op_map_add: 2-operand push layout [rsp+...] (16-byte aligned)
MA_VAL   equ 0     ; value Value (TOS, pushed last)
MA_KEY   equ 8     ; key Value (TOS1)
MA_SIZE  equ 16

; op_contains_op: push layout with invert at bottom [rsp+...] (16-byte aligned)
CN_RIGHT equ 0     ; container Value
CN_LEFT  equ 8     ; value Value
CN_INV   equ 16    ; invert flag (0 = in, 1 = not in)
CN_SIZE  equ 32

;; ============================================================================
;; op_binary_subscr(stack: obj, key) -> DISPATCH (pushes obj[key])
;;
;; Pop key, pop obj, call mp_subscript or sq_item, push result.
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
DEF_FUNC_BARE op_binary_subscr
    PUBLISH_FRAME
    ; Specialize, then run generically this time.  A list or a tuple indexed
    ; by an int immediate is the overwhelming majority of subscripts, and both
    ; can be read inline; everything else keeps the protocol below.
    ;
    ; The check reads the two operands without touching r13, so a site that
    ; does not qualify has paid four instructions and nothing else.
    mov r8, [r13 - 8]           ; the key Value
    V_IS_INT r8, r9
    jb .bs_no_spec
    mov r8, [r13 - 16]          ; the container Value
    V_TEST_PTR r8, r9
    ja .bs_no_spec
    mov r8, [r8 + PyObject.ob_type]
    lea r9, [rel list_type]
    cmp r8, r9
    je .bs_spec_list
    lea r9, [rel tuple_type]
    cmp r8, r9
    jne .bs_no_spec
    mov byte [rbx - 2], OP_BINARY_SUBSCR_TUPLE_INT
    jmp .bs_no_spec
.bs_spec_list:
    mov byte [rbx - 2], OP_BINARY_SUBSCR_LIST_INT
.bs_no_spec:

    VPOP rsi                   ; rsi = key Value
    VPOP rdi                   ; rdi = obj Value

    push rdi                   ; [rsp + BSUB_OBJ] = obj Value
    push rsi                   ; [rsp + BSUB_KEY] = key Value

    ; Non-pointer Values can't be subscripted (int, float, etc.)
    V_TEST_PTR rdi, rax
    ja .subscr_error
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .try_sequence
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .try_sequence

    ; Call mp_subscript(rdi = obj, rsi = key Value) -> rax = Value
    call rax
    jmp .subscr_done

.try_sequence:
    ; Try sq_item (need to convert key to int64)
    mov rdi, [rsp + BSUB_OBJ]  ; reload obj
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .no_subscript
    mov rcx, [rax + PySequenceMethods.sq_item]
    test rcx, rcx
    jz .no_subscript

    ; Convert key to int64
    mov rdi, [rsp + BSUB_KEY]  ; key Value
    V_IS_INT rdi, rax
    jae .seq_key_smallint
    call int_to_i64
    mov rsi, rax               ; rsi = int64 index
    jmp .seq_key_ready
.seq_key_smallint:
    mov rsi, rdi
    V_TO_I64 rsi               ; rsi = int64 index
.seq_key_ready:

    mov rdi, [rsp + BSUB_OBJ]  ; reload obj
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    mov rax, [rax + PySequenceMethods.sq_item]
    call rax
    jmp .subscr_done

.no_subscript:
    ; Try __class_getitem__ on type objects FIRST (for MyClass[args] syntax)
    ; obj is already verified to be a heap pointer at entry.
    mov rdi, [rsp + BSUB_OBJ]
    ; "Is this object a class?" is TYPE_FLAG_METATYPE on its type, not a
    ; comparison against the two metatypes this tree happens to ship: a class
    ; built by a metaclass of its own answers no to those.  os.PathLike is one
    ; -- an ABC -- and `os.PathLike[str]` was "object is not subscriptable".
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .try_getitem_dunder
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .try_class_getitem

.try_getitem_dunder:
    ; Try __getitem__ on heaptype
    mov rdi, [rsp + BSUB_OBJ]
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .subscr_error
    extern dunder_getitem
    extern dunder_call_2
    mov rsi, [rsp + BSUB_KEY] ; key Value
    lea rdx, [rel dunder_getitem]
    call dunder_call_2          ; err: 0, absent or raised, falls through `jnz .subscr_done`
    test rax, rax
    jnz .subscr_done
    jmp .subscr_error

.try_class_getitem:
    ; `type[int]` is a special case in CPython, taken before any lookup, and
    ; type itself carries no __class_getitem__ -- hasattr(type,
    ; "__class_getitem__") is False there and it is not in type.__dict__.
    ; Registering one to make the subscript work made both answer yes, which
    ; is what typing and the ABCs read to decide whether something is
    ; subscriptable at all.
    mov rdi, [rsp + BSUB_OBJ]
    lea rax, [rel type_type]
    cmp rdi, rax
    jne .cgi_lookup
    mov rsi, [rsp + BSUB_KEY]       ; key Value
    extern generic_alias_new
    call generic_alias_new
    jmp .subscr_done

.cgi_lookup:
    ; obj is a type — look up __class_getitem__ in its tp_dict (walk MRO)
    extern dunder_lookup
    extern classmethod_type
    mov rdi, [rsp + BSUB_OBJ]     ; obj (the type itself)
    CSTRING rsi, "__class_getitem__"
    call dunder_lookup
    test rax, rax               ; owned Value; 0 is the miss
    jz .subscr_error
    V_TEST_PTR rax, rcx
    ja .subscr_error

    ; Check if it's a classmethod wrapper — unwrap keeping an owned ref.
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel classmethod_type]
    cmp rcx, rdx
    je .cgi_unwrap_cm
    extern classmethod_descriptor_type
    lea rdx, [rel classmethod_descriptor_type]
    cmp rcx, rdx
    jne .cgi_not_classmethod
.cgi_unwrap_cm:

    mov r8, [rax + PyClassMethodObject.cm_callable]
    INCREF_V_VM r8, rcx
    push r8
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rax
    V_TEST_PTR rax, rcx
    ja .subscr_error

.cgi_not_classmethod:
    ; Call func(cls, key): tp_call(func, &[cls, key], 2)
    mov rdi, rax
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_call]
    test rcx, rcx
    jnz .cgi_do_call
    call obj_decref
    jmp .subscr_error
.cgi_do_call:
    ; Save owned callable + build args array [cls, key]
    push rdi
    sub rsp, 8
    sub rsp, 16
    mov rax, [rsp + 32 + BSUB_OBJ]  ; obj (type/cls)
    mov [rsp], rax                   ; args[0] = cls
    mov rax, [rsp + 32 + BSUB_KEY]  ; key Value
    mov [rsp + 8], rax               ; args[1] = key
    mov rsi, rsp                     ; args ptr
    mov edx, 2                       ; nargs = 2
    call rcx
    add rsp, 16                      ; pop args
    mov r8, rax
    add rsp, 8
    pop rdi                          ; owned callable
    push r8
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    jmp .subscr_done

.subscr_error:
    ; CPython names what was subscripted, and names a class differently from
    ; an instance: "type 'C' is not subscriptable" against "'C' object is not
    ; subscriptable".  A program reads the first to tell a missing
    ; __class_getitem__ from a missing __getitem__.
    mov rdi, [rsp + BSUB_OBJ]
    V_TEST_PTR rdi, rax
    ja .sub_err_instance
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .sub_err_instance
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .sub_err_instance
    mov rsi, rdi
    extern raise_type_error_with_typename
    CSTRING rdi, `type '\x01' is not subscriptable`
    call raise_type_error_with_typename
.sub_err_instance:
    mov rsi, [rsp + BSUB_OBJ]
    extern raise_type_error_with_name
    CSTRING rdi, `'\x01' object is not subscriptable`
    call raise_type_error_with_name

.subscr_done:
    ; rax = result Value
    ;
    ; The NULL test comes BEFORE the operands are released.  The unwinder
    ; restores r13 to the pre-instruction stack depth, so the operands remain
    ; on the value stack for unwind cleanup (releasing them here would double-free).
    test rax, rax
    jz .bs_slot_failed
    push rax                   ; save result Value (+16 with pad)
    sub rsp, 8
    mov rdi, [rsp + 16 + BSUB_KEY]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + 16 + BSUB_OBJ]
    DECREF_V_VM rdi, rsi
    add rsp, 8
    pop rax
    add rsp, BSUB_SIZE

    VPUSH rax
    DISPATCH_SKIP 1
.bs_slot_failed:
    ; A slot that answers NULL is REPORTING, not answering.  This pushed it
    ; and carried on, so `a[3]` as a statement left the exception pending
    ; with nothing to attach it to and it surfaced at whatever ran next --
    ; CPython's BINARY_SUBSCR is `ERROR_IF(res == NULL, error)`.
    ;
    ; It went unnoticed because every mp_subscript in the tree until now
    ; RAISED instead, tail-jumping into the unwinder.  array's cannot: the
    ; sequence iterator has to be able to CATCH the IndexError it raises and
    ; read it as exhaustion, which a tail-jump takes straight past.
    add rsp, BSUB_SIZE
    cmp qword [r15 + ThreadState.current_exception], 0
    je .bs_no_exception
    ; No `leave`: this handler is DEF_FUNC_BARE and carves its own space,
    ; which the add above has already given back.
    jmp eval_exception_unwind
.bs_no_exception:
    ; A NULL with nothing pending has no coherent value to stand for either.
    RAISE exc_TypeError_type, "subscript failed without an exception"
END_FUNC op_binary_subscr

;; ============================================================================
;; op_store_subscr(stack: value, obj, key) -> DISPATCH (obj[key] = value)
;;
;; Stack: value, obj, key (TOS)
;; Pop key, pop obj, pop value.
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
DEF_FUNC_BARE op_store_subscr
    PUBLISH_FRAME
    ; Specialize, then run generically this time -- as op_binary_subscr does,
    ; and for the same operand shape.  Only list is worth it: dict's
    ; mp_ass_subscript is already a two-instruction trampoline into dict_set,
    ; where list's goes through list_ass_subscript and then list_setitem, each
    ; with a prologue of its own.
    mov r8, [r13 - 8]           ; the key Value
    V_IS_INT r8, r9
    jb .ss_no_spec
    mov r8, [r13 - 16]          ; the container Value
    V_TEST_PTR r8, r9
    ja .ss_no_spec
    lea r9, [rel list_type]
    cmp [r8 + PyObject.ob_type], r9
    jne .ss_no_spec
    mov byte [rbx - 2], OP_STORE_SUBSCR_LIST_INT
.ss_no_spec:

    VPOP rsi                   ; key Value
    VPOP rdi                   ; obj Value
    VPOP rdx                   ; value Value

    sub rsp, 8                 ; pad for 16-byte alignment (32B total)
    push rdi                   ; [rsp + SSUB_OBJ] = obj Value
    push rsi                   ; [rsp + SSUB_KEY] = key Value
    push rdx                   ; [rsp + SSUB_VAL] = value Value

    ; Non-pointer Values can't be subscript-assigned
    V_TEST_PTR rdi, rax
    ja .store_type_error

    ; Try mp_ass_subscript first
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .store_try_seq
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .store_try_seq

    ; Call mp_ass_subscript(obj, key Value, value Value)
    call rax
    jmp .store_done

.store_try_seq:
    ; Try sq_ass_item
    mov rdi, [rsp + SSUB_OBJ]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .store_error
    mov rcx, [rax + PySequenceMethods.sq_ass_item]
    test rcx, rcx
    jz .store_error

    ; Convert key to int64
    mov rdi, [rsp + SSUB_KEY]  ; key Value
    call int_to_i64
    mov rsi, rax               ; index

    mov rdi, [rsp + SSUB_OBJ]
    mov rdx, [rsp + SSUB_VAL]  ; value Value
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    mov rax, [rax + PySequenceMethods.sq_ass_item]
    call rax
    jmp .store_done

.store_error:
    ; Try __setitem__ on heaptype
    mov rdi, [rsp + SSUB_OBJ]
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .store_type_error

    ; Look up __setitem__
    extern dunder_setitem
    mov rdi, [rsp + SSUB_OBJ]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel dunder_setitem]
    call dunder_lookup
    V_TEST_PTR rax, rdx         ; owned Value; 0 or immediate -> miss
    ja .store_type_error

    ; Call __setitem__(self, key, value) via tp_call
    mov rcx, rax              ; owned func
    mov rax, [rcx + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jnz .ssub_do_call
    mov rdi, rcx
    call obj_decref
    jmp .store_type_error
.ssub_do_call:
    push rcx
    sub rsp, 8
    ; Build the args array: [self, key, value]
    sub rsp, 32               ; three Values, rsp stays aligned
    mov r8, [rsp + 48 + SSUB_OBJ]
    mov [rsp], r8
    mov r8, [rsp + 48 + SSUB_KEY]
    mov [rsp + 8], r8
    mov r8, [rsp + 48 + SSUB_VAL]
    mov [rsp + 16], r8
    mov rdi, rcx              ; callable
    mov rsi, rsp              ; args ptr
    mov edx, 3                ; nargs
    call rax
    add rsp, 32               ; pop the args array
    mov r8, rax
    add rsp, 8
    pop rdi                   ; owned __setitem__ func
    push r8
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL_JUMP
    DECREF_V_VM rax, rcx         ; discard __setitem__ return value
    xor eax, eax
    jmp .store_done

.store_type_error:
    RAISE exc_TypeError_type, "object does not support item assignment"

.store_done:
    ; mp_ass_subscript reports failure with -1 (like tp_setattr).  On failure
    ; leave the operands on the value stack: the unwinder restores r13 to the
    ; pre-instruction depth and releases them there.
    test eax, eax
    js .ss_slot_failed
    mov rdi, [rsp + SSUB_VAL]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + SSUB_KEY]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + SSUB_OBJ]
    DECREF_V_VM rdi, rsi
    add rsp, SSUB_SIZE
    DISPATCH_SKIP 1
.ss_slot_failed:
    add rsp, SSUB_SIZE
    cmp qword [r15 + ThreadState.current_exception], 0
    je .ss_no_exception
    jmp eval_exception_unwind
.ss_no_exception:
    RAISE exc_TypeError_type, \
          "item assignment failed without an exception"
END_FUNC op_store_subscr

;; ============================================================================
;; op_build_tuple(ecx=count, stack: items...) -> DISPATCH (pushes tuple)
;;
;; ecx = count (number of items to pop)
;; Items are on stack bottom-to-top: first item deepest.
;; Delegates to tuple_new_from_stack to steal items directly into inline
;; ob_item without zero-filling first and before GC tracking.
;; ============================================================================
DEF_FUNC_BARE op_build_tuple
    PUBLISH_FRAME
    mov rdx, rcx
    shl rdx, 3                  ; count * 8
    mov rdi, r13
    sub rdi, rdx                ; rdi = items ptr on value stack
    mov rsi, rcx                ; rsi = count
    push rdi                    ; [rsp + 8] = post-pop r13
    sub rsp, 8                  ; 16-byte align
    extern tuple_new_from_stack
    call tuple_new_from_stack
    add rsp, 8
    pop r13                     ; pop all count items at once
    VPUSH_PTR rax
    DISPATCH
END_FUNC op_build_tuple

;; ============================================================================
;; op_build_list(ecx=count, stack: items...) -> DISPATCH (pushes list)
;;
;; ecx = count
;; ============================================================================
BL_COUNT    equ 8
BL_LIST     equ 16
DEF_FUNC op_build_list, 24   ; + 0 pushes; a handler is entered ALIGNED, so this is 8 mod 16
    PUBLISH_FRAME

    mov [rbp - BL_COUNT], rcx           ; save count

    ; The items are already a contiguous array of Values on the value stack,
    ; which is exactly the shape the list's own array has.  So this is one
    ; ap_memcpy and nothing else.
    ;
    ; It was a `call list_append` per item followed by a SECOND pass calling
    ; DECREF_V on every one of them -- because list_append takes a reference
    ; of its own and the stack's reference was being given away, so every
    ; item was incremented and then immediately decremented.  Moving the
    ; references wholesale is what CPython's _PyList_FromArraySteal does, and
    ; it is why that one can memcpy too.
    mov rdi, rcx
    call list_new_filled
    mov [rbp - BL_LIST], rax

    mov rcx, [rbp - BL_COUNT]
    test rcx, rcx
    jz .build_list_push

    mov rdi, rcx
    shl rdi, 3
    sub r13, rdi               ; pop all items; their references move
    mov rsi, r13
    mov rdi, [rbp - BL_LIST]
    mov [rdi + PyListObject.ob_size], rcx
    mov rdi, [rdi + PyListObject.ob_item]
    mov rdx, rcx
    shl rdx, 3
    call ap_memcpy

.build_list_push:
    mov rax, [rbp - BL_LIST]
    VPUSH_PTR rax
    leave
    DISPATCH
END_FUNC op_build_list

;; ============================================================================
;; op_build_map(ecx=count, stack: k0, v0, ...) -> DISPATCH (pushes dict)
;;
;; ecx = count (number of key/value pairs)
;; Stack (bottom to top): key0, val0, key1, val1, ...
;; ============================================================================
BM_COUNT    equ 8
BM_DICT     equ 16
DEF_FUNC op_build_map, 24   ; + 0 pushes; a handler is entered ALIGNED, so this is 8 mod 16
    PUBLISH_FRAME

    mov [rbp - BM_COUNT], rcx           ; save count

    call dict_new
    mov [rbp - BM_DICT], rax          ; save dict

    ; The count is known, so take the room once.  A twenty-key literal grew
    ; its table twice on the way, rehashing everything each time.
    mov rdi, rax
    mov rsi, [rbp - BM_COUNT]
    extern dict_reserve
    call dict_reserve

    ; Total items on stack = count * 2
    mov rcx, [rbp - BM_COUNT]
    shl rcx, 1                 ; count * 2
    test rcx, rcx
    jz .build_map_push

    mov rdi, rcx
    shl rdi, 3                 ; total_items * 8 bytes/slot
    sub r13, rdi               ; pop all items

    xor edx, edx              ; pair index
.build_map_fill:
    cmp rdx, [rbp - BM_COUNT]
    jge .build_map_push
    push rdx
    sub rsp, 8                  ; pad: a handler is entered 16-aligned, so the
                                ; single push above leaves the call 8 out
    mov rdi, [rbp - BM_DICT]         ; dict
    mov rax, rdx
    shl rax, 4                 ; pair_index * 16 (2 payload slots)
    mov rsi, [r13 + rax]      ; key (owned)
    mov rdx, [r13 + rax + 8]  ; value (owned)
    call dict_set_steal_kv
    ERR_M1 .build_map_fail
    add rsp, 8
    pop rdx
    inc rdx
    jmp .build_map_fill

.build_map_fail:
    add rsp, 8
    pop rdx                    ; failing pair index i (pairs 0..i-1 owned by BM_DICT)
    ; Release unstolen slots [i*2 .. count*2 - 1]
    shl rdx, 1
    mov rcx, [rbp - BM_COUNT]
    shl rcx, 1
.build_map_fail_loop:
    cmp rdx, rcx
    jge .build_map_fail_done
    mov rdi, [r13 + rdx*8]
    push rdx
    push rcx
    DECREF_V_VM rdi, rsi
    pop rcx
    pop rdx
    inc rdx
    jmp .build_map_fail_loop
.build_map_fail_done:
    mov rdi, [rbp - BM_DICT]
    call obj_decref
    PUBLISH_SP_VM              ; r13 already popped all count*2 slots (Rule B)
    leave
    jmp eval_exception_unwind

.build_map_push:
    mov rax, [rbp - BM_DICT]
    VPUSH_PTR rax
    leave
    DISPATCH
END_FUNC op_build_map

;; ============================================================================
;; op_build_const_key_map(ecx=count, stack: vals..., keys) -> DISPATCH (dict)
;;
;; ecx = count
;; Stack: val0, val1, ..., valN-1, keys_tuple (TOS)
;; ============================================================================
CKM_COUNT   equ 8
CKM_KEYS    equ 16
CKM_DICT    equ 24
CKM_I       equ 32        ; loop index (in frame so dict_set calls stay 16-aligned)
DEF_FUNC op_build_const_key_map, 40   ; + 0 pushes; a handler is entered ALIGNED, so this is 8 mod 16
    PUBLISH_FRAME

    mov [rbp - CKM_COUNT], rcx           ; count

    ; Pop keys tuple from TOS
    VPOP rax
    mov [rbp - CKM_KEYS], rax          ; keys tuple

    call dict_new
    mov [rbp - CKM_DICT], rax          ; dict

    ; The keys tuple names them all, so take the room once.
    mov rdi, rax
    mov rsi, [rbp - CKM_COUNT]
    call dict_reserve

    ; Pop values
    mov rcx, [rbp - CKM_COUNT]
    test rcx, rcx
    jz .bckm_done

    mov rdi, rcx
    shl rdi, 3                 ; count * 8 bytes/slot
    sub r13, rdi               ; pop all items

    mov qword [rbp - CKM_I], 0
.bckm_fill:
    mov rdx, [rbp - CKM_I]
    cmp rdx, [rbp - CKM_COUNT]
    jge .bckm_decref_keys
    mov rdi, [rbp - CKM_DICT]         ; dict
    mov rax, [rbp - CKM_KEYS]         ; keys tuple
    mov r10, [rax + PyTupleObject.ob_item]       ; payloads
    mov rsi, [r10 + rdx*8]                        ; key (borrowed from tuple)
    mov rdx, [r13 + rdx*8]                        ; value (owned on stack)
    call dict_set_steal_v
    ERR_M1 .bckm_fail
    inc qword [rbp - CKM_I]
    jmp .bckm_fill

.bckm_fail:
    ; Values 0..i-1 are owned by CKM_DICT; release unstolen i..count-1.
    mov rdx, [rbp - CKM_I]
    mov rcx, [rbp - CKM_COUNT]
.bckm_fail_loop:
    cmp rdx, rcx
    jge .bckm_fail_done
    mov rdi, [r13 + rdx*8]
    push rdx
    push rcx
    DECREF_V_VM rdi, rsi
    pop rcx
    pop rdx
    inc rdx
    jmp .bckm_fail_loop
.bckm_fail_done:
    mov rdi, [rbp - CKM_KEYS]
    call obj_decref
    mov rdi, [rbp - CKM_DICT]
    call obj_decref
    PUBLISH_SP_VM              ; r13 already popped keys + all count values (Rule B)
    leave
    jmp eval_exception_unwind

.bckm_done:
.bckm_decref_keys:
    ; DECREF keys tuple
    mov rdi, [rbp - CKM_KEYS]
    call obj_decref

.bckm_push:
    mov rax, [rbp - CKM_DICT]
    VPUSH_PTR rax
    leave
    DISPATCH
END_FUNC op_build_const_key_map


;; ============================================================================
;; op_get_iter(stack: obj) -> DISPATCH (pushes iterator)
;;
;; Pop obj, call tp_iter, push iterator.
;; ============================================================================
DEF_FUNC_BARE op_get_iter
    PUBLISH_FRAME
    VPOP rdi                   ; rdi = iterable Value
    PUBLISH_SP_VM              ; handler owns rdi now; prevent unwind double-DECREF
    V_TEST_PTR rdi, rax
    ja .use_get_iterator

    ; Fast path for static (non-heaptype) types with tp_iter.
    mov rcx, [rdi + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jnz .use_get_iterator
    mov rax, [rcx + PyTypeObject.tp_iter]
    test rax, rax
    jz .use_get_iterator

    push rdi                   ; save iterable ([rsp + 8])
    sub rsp, 8                 ; 16-byte align
    call rax                   ; tp_iter(obj) -> iterator or 0
    mov rdi, [rsp + 8]
    mov [rsp + 8], rax
    call obj_decref            ; guaranteed heap ptr on fast path
    mov rax, [rsp + 8]
    add rsp, 16
    ERR_NULL_JUMP
    VPUSH_PTR rax
    DISPATCH

.use_get_iterator:
    push rdi                   ; save iterable Value ([rsp + 8])
    sub rsp, 8                 ; 16-byte align
    extern get_iterator
    call get_iterator          ; err: 0 checked after releasing iterable
    mov rdi, [rsp + 8]
    mov [rsp + 8], rax
    DECREF_V rdi, rcx
    mov rax, [rsp + 8]
    add rsp, 16
    ERR_NULL_JUMP
    VPUSH_PTR rax
    DISPATCH
END_FUNC op_get_iter

;; ============================================================================
;; op_for_iter(ecx=delta, stack: iter) -> DISPATCH (pushes next, or pops+jumps)
;;
;; ecx = jump offset (instruction words) if exhausted
;; TOS = iterator
;; If iterator has next: push value (iterator stays on stack)
;; If exhausted: pop iterator, jump forward by arg
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
align 16
DEF_FUNC_BARE op_for_iter
    PUBLISH_FRAME
    push rcx                   ; save jump offset on machine stack
    ; Snapshot what was pending before the step.  current_exception doubles
    ; as "the exception being handled", so inside an `except` block it is
    ; non-NULL for reasons that have nothing to do with this iterator; only
    ; a *change* across the call means the iterator raised.
    push qword [r15 + ThreadState.current_exception]

    ; Peek at iterator (don't pop yet)
    VPEEK rdi

    ; Try to specialize (first execution)
    extern eval_hook_mask
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR
    jnz .fi_no_specialize
    mov rax, [rdi + PyObject.ob_type]
    lea rdx, [rel range_iter_type]
    cmp rax, rdx
    je .fi_specialize_range
    lea rdx, [rel list_iter_type]
    cmp rax, rdx
    je .fi_specialize_list
    jmp .fi_no_specialize

.fi_specialize_range:
    cmp qword [rel eval_hook_mask], 0
    jne .fi_spec_range_plain
    cmp byte [rbx + 2], OP_STORE_FAST
    jne .fi_spec_range_plain
    mov byte [rbx - 2], OP_FOR_ITER_RANGE_STORE_FAST
    jmp .fi_no_specialize
.fi_spec_range_plain:
    mov byte [rbx - 2], OP_FOR_ITER_RANGE
    jmp .fi_no_specialize      ; continue with normal execution this time

.fi_specialize_list:
    mov byte [rbx - 2], OP_FOR_ITER_LIST
    ; fall through to normal execution

.fi_no_specialize:
    ; Call tp_iternext(iterator)
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, rax               ; save type
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jnz .have_iternext

    ; tp_iternext NULL — try __next__ on heaptype
    mov rdx, [rcx + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .exhausted
    extern dunder_next
    lea rsi, [rel dunder_next]
    extern dunder_call_1
    call dunder_call_1          ; err: 0, absent or raised, falls through `jnz .check_next_result`
    test rax, rax
    jnz .check_next_result     ; got a value
    jmp .next_null

.have_iternext:
    call rax
.check_next_result:
    ; rax is the Value tp_iternext or __next__ returned, and 0 is the unique
    ; NULL encoding (integer 0 is V_INT_BIAS), so test rax directly.
    test rax, rax
    jnz .next_got_value

.next_null:
    ; A NULL result means exhaustion unless the step left a new exception
    ; pending (covering both __next__ and generators with tp_iternext).
    mov rax, [r15 + ThreadState.current_exception]
    cmp rax, [rsp]             ; unchanged from before the step?
    je .exhausted
    test rax, rax
    jz .exhausted

    extern exc_StopIteration_type
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel exc_StopIteration_type]
    cmp rcx, rdx
    jne .next_propagate        ; a real error ends the loop by raising

    ; A StopIteration reaching here is the exhaustion signal itself; fire
    ; legacy sys.settrace 'exception' before clearing it (matching CPython's
    ; FOR_ITER monitor_raise), then put back whatever was being handled before.
    test qword [rel eval_hook_mask], 2
    jz .fi_explicit_clear
    push rax                    ; hold StopIteration ref to check if cb raised
    push rax                    ; 16-byte stack alignment
    INCREF rax
    extern systrace_exception
    call systrace_exception
    pop rax
    add rsp, 8
    mov rcx, [r15 + ThreadState.current_exception]
    cmp rcx, rax
    jne .fi_explicit_cb_raised
    mov rdi, rax
    call obj_decref             ; drop our saved ref
    mov rax, [r15 + ThreadState.current_exception]
.fi_explicit_clear:
    mov rdi, rax
    call obj_decref
    mov rax, [rsp]
    mov [r15 + ThreadState.current_exception], rax
    jmp .exhausted_explicit
.fi_explicit_cb_raised:
    mov rdi, rax
    call obj_decref             ; drop our saved ref; new exc is pending
    jmp .next_propagate

.next_propagate:
    add rsp, 16                ; discard the saved exception and jump offset
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.next_got_value:

    ; Got a value - push it (iterator stays on stack)
    add rsp, 16                ; discard saved exception and jump offset
    VPUSH rax

    ; Skip 1 CACHE entry = 2 bytes
    add rbx, 2
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR
    jnz .fi_mon_branch_next
    DISPATCH

.fi_mon_branch_next:
    PUBLISH_SP_VM
    mov rdi, [r12 + PyFrame.code]
    lea r10, [rdi + PyCodeObject.co_code]
    mov rax, rbx
    sub rax, r10                ; to_off = from_off + 4
    V_PACK_I64 rax, r11
    mov rcx, rax                ; arg0 = to_off
    lea rdx, [rbx - 4]
    sub rdx, r10                ; from_off
    mov esi, MON_EV_BRANCH
    xor r8d, r8d
    mov r9d, 1
    extern mon_fire_event
    call mon_fire_event
    ERR_M1_JUMP
    DISPATCH

.exhausted:
    ; CPython 3.12: FOR_ITER exhausted pops the iterator and jumps by (arg + 1)
    ; instruction words past the CACHE. The +1 skips the END_FOR instruction.
    add rsp, 8                 ; drop the saved exception snapshot
    pop rcx                    ; restore jump offset
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR | 2
    jnz .fi_mon_exhausted_impl
    lea rcx, [rcx + 1]        ; arg + 1 (skip END_FOR too)
    add rbx, 2                 ; skip cache first
    lea rbx, [rbx + rcx*2]    ; then jump forward

    ; Now pop and DECREF the iterator (safe: rbx/r13 are callee-saved)
    VPOP rdi
    DECREF_V_VM rdi, rsi

    DISPATCH

.exhausted_explicit:
    ; Explicit StopIteration caught from __next__ (no STOP_ITERATION event).
    add rsp, 8
    pop rcx
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR
    jnz .fi_mon_exhausted_branch
    lea rcx, [rcx + 1]
    add rbx, 2
    lea rbx, [rbx + rcx*2]
    VPOP rdi
    DECREF_V_VM rdi, rsi
    DISPATCH

.fi_mon_exhausted_impl:
    ; Fire STOP_ITERATION (PEP 669 and/or legacy sys.settrace 'exception') for
    ; implicit generator/coro exhaustion at the END_FOR offset.
    push rcx
    push rcx                    ; keep 16-byte alignment
    test qword [rel eval_hook_mask], 2
    jz .fi_no_trace_stop
    mov rdi, [r12 + PyFrame.code]
    lea r10, [rdi + PyCodeObject.co_code]
    lea rsi, [rbx + 2]
    lea rsi, [rsi + rcx*2]
    sub rsi, r10                ; end_for_off = from_off + 4 + arg*2
    VPEEK rdx                   ; iterator (still on stack)
    mov rdi, r12
    xor ecx, ecx                ; is_send = 0 (FOR_ITER)
    extern systrace_stop_iteration
    call systrace_stop_iteration ; err: -1 checked below -> .fi_stop_exc
    test eax, eax
    js .fi_stop_exc
    mov rcx, [rsp]
.fi_no_trace_stop:
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR
    jz .fi_trace_only_done
    mov rdi, [r12 + PyFrame.code]
    lea r10, [rdi + PyCodeObject.co_code]
    lea rsi, [rbx + 2]
    lea rsi, [rsi + rcx*2]
    sub rsi, r10                ; end_for_off = from_off + 4 + arg*2
    VPEEK rdx                   ; iterator (still on stack)
    mov rdi, r12
    extern mon_on_stop_iteration
    call mon_on_stop_iteration  ; err: -1 checked below -> .fi_stop_exc
    test eax, eax
    js .fi_stop_exc
    pop rcx
    pop rcx
.fi_mon_exhausted_branch:
    lea rax, [rcx + 1]
    lea rdx, [rbx + 2]
    lea rax, [rdx + rax*2]      ; new_rbx = target past END_FOR
    push rax
    push rax                    ; keep 16-byte alignment
    VPOP rdi
    PUBLISH_SP_VM
    DECREF_V_VM rdi, rsi
    mov rdi, [r12 + PyFrame.code]
    lea r10, [rdi + PyCodeObject.co_code]
    mov rax, [rsp]              ; new_rbx
    sub rax, r10                ; to_off
    V_PACK_I64 rax, r11
    mov rcx, rax
    lea rdx, [rbx - 2]
    sub rdx, r10                ; from_off
    mov esi, MON_EV_BRANCH
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_event
    ERR_M1_JUMP
    pop rbx
    add rsp, 8
    DISPATCH
.fi_trace_only_done:
    pop rcx
    pop rcx
    lea rcx, [rcx + 1]
    add rbx, 2
    lea rbx, [rbx + rcx*2]
    VPOP rdi
    DECREF_V_VM rdi, rsi
    DISPATCH
.fi_stop_exc:
    add rsp, 16
    PUBLISH_SP_VM
    jmp eval_exception_unwind
END_FUNC op_for_iter

;; ============================================================================
;; op_end_for(stack: iter, val) -> DISPATCH (pops both)
;;
;; In Python 3.12, END_FOR (opcode 4) pops TOS (the exhausted iterator value).
;; Actually END_FOR pops 2 items in 3.12.
;; ============================================================================
DEF_FUNC_BARE op_end_for
    ; Pop TOS (end-of-iteration sentinel / last value)
    VPOP rdi
    DECREF_V_LEAF rdi, rsi
    ; Pop the iterator
    VPOP rdi
    DECREF_V_LEAF rdi, rsi
    DISPATCH
END_FUNC op_end_for

;; ============================================================================
;; op_list_append(ecx=pos, stack: ..., val) -> DISPATCH (appends val to list)
;;
;; ecx = position (1-based from TOS before the value to append)
;; list is at stack[-(ecx+1)] relative to current TOS
;; Pop TOS (value), append to list.
;; ============================================================================
DEF_FUNC_BARE op_list_append
    PUBLISH_FRAME
    ; TOS = owned value to append (steal-on-success; on -1 unwinder frees slot)
    VPOP rsi                   ; rsi = value Value

    ; list is at stack[-(ecx)] after popping (payload slots)
    neg rcx
    shl rcx, 3                ; -ecx * 8
    mov rdi, [r13 + rcx]      ; rdi = list

    call list_append_steal
    ERR_M1_JUMP

    DISPATCH
END_FUNC op_list_append

;; ============================================================================
;; op_list_extend(ecx=pos, stack: ..., iterable) -> DISPATCH (extends list)
;;
;; ecx = position (list at stack[-(ecx)] after pop)
;; Pop TOS (iterable), extend list.
;; ============================================================================
; CURSOR holds the items pointer on the fast path, the iterator on the slow one
LE_LIST     equ 8
LE_ITERABLE equ 16
LE_COUNT    equ 24
LE_CURSOR   equ 32
LE_EXC      equ 40        ; current_exception before the iteration started
LE_I        equ 48        ; loop index (in frame so list_append calls stay 16-aligned)
LE_TYPE     equ 56        ; the operand's type, for the message
DEF_FUNC op_list_extend, 72   ; + 0 pushes; a handler is entered ALIGNED, so this is 8 mod 16
    PUBLISH_FRAME
    ; locals: [rbp - LE_LIST]=list, [rbp - LE_ITERABLE]=iterable, [rbp - LE_COUNT]=count, [rbp - LE_CURSOR]=items

    ; TOS = iterable
    VPOP rsi                   ; rsi = iterable Value
    mov [rbp - LE_ITERABLE], rsi          ; save iterable
    ; Its type, for the message: an immediate int or float has no ob_type.
    extern int_type
    extern float_type
    V_TEST_PTR rsi, rax
    ja .le_imm_type
    mov rax, [rsi + PyObject.ob_type]
    mov [rbp - LE_TYPE], rax
    jmp .le_is_ptr
.le_imm_type:
    lea rax, [rel int_type]
    V_IS_FLOAT rsi, rdx
    ja .le_imm_stored
    lea rax, [rel float_type]
.le_imm_stored:
    mov [rbp - LE_TYPE], rax
    jmp .extend_type_error
.le_is_ptr:

    ; list is at stack[-(ecx)] after popping (payload slots)
    neg rcx
    shl rcx, 3                ; -ecx * 8
    mov rdi, [r13 + rcx]      ; rdi = list
    mov [rbp - LE_LIST], rdi           ; save list

    ; Get iterable type to extract items
    mov rax, [rsi + PyObject.ob_type]

    lea rdx, [rel tuple_type]
    cmp rax, rdx
    je .extend_tuple

    lea rdx, [rel list_type]
    cmp rax, rdx
    je .extend_list

    ; Generic iterable: use tp_iter/tp_iternext
    jmp .extend_generic

    ; Tuples and lists both store a contiguous Value array and length; pass
    ; the whole slice to list_extend_from_array to grow once and copy in bulk.
.extend_tuple:
    mov rdx, [rsi + PyTupleObject.ob_size]
    mov rsi, [rsi + PyTupleObject.ob_item]
    jmp .extend_from_array

.extend_list:
    mov rdi, [rbp - LE_LIST]
    extern list_extend_from_list
    call list_extend_from_list
    ERR_M1_JUMP
    jmp .extend_done

.extend_from_array:
    mov rdi, [rbp - LE_LIST]
    extern list_extend_from_array
    call list_extend_from_array
    ERR_M1_JUMP
    jmp .extend_done

.extend_generic:
    ; get_iterator_opt, not a tp_iter read: an object with __getitem__
    ; and no __iter__ is iterable, and the slot read rejected it.
    ; This is what `f(*seq)`, `[*seq]` and `(*seq,)` compile to.
    mov rdi, [rbp - LE_ITERABLE]         ; iterable
    call get_iterator_opt
    ERR_PENDING_JUMP
    test rax, rax
    jz .extend_type_error
    mov [rbp - LE_CURSOR], rax          ; save iterator (reusing locals slot)

    DUNDER_EXC_SAVE [rbp - LE_EXC]
.extend_generic_loop:
    mov rdi, [rbp - LE_CURSOR]         ; iterator
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz .extend_generic_done
    mov rdi, [rbp - LE_CURSOR]
    call rax                   ; tp_iternext(iter) → Value or NULL (0)
    test rax, rax
    jz .extend_generic_done    ; StopIteration

    ; Append to list (steal-on-success)
    push rax
    sub rsp, 8                 ; 16-byte align
    mov rdi, [rbp - LE_LIST]          ; list
    mov rsi, rax
    call list_append_steal
    ERR_M1 .extend_generic_fail
    add rsp, 16
    jmp .extend_generic_loop

.extend_generic_fail:
    mov rdi, [rsp + 8]
    DECREF_V_VM rdi, rsi
    add rsp, 16
    mov rdi, [rbp - LE_CURSOR]
    call obj_decref
    leave
    jmp eval_exception_unwind

.extend_generic_done:
    ; DECREF iterator
    mov rdi, [rbp - LE_CURSOR]
    call obj_decref

    ; tp_iternext returns NULL both on clean exhaustion and when iteration
    ; (e.g. __next__ or legacy __getitem__) raised; distinguish the two here so
    ; exceptions propagate immediately instead of silently truncating the list.
    EXC_RAISED_SINCE [rbp - LE_EXC], rcx, .extend_generic_raised

.extend_done:
    ; DECREF iterable
    mov rdi, [rbp - LE_ITERABLE]
    call obj_decref

    leave
    DISPATCH

.extend_generic_raised:
    ; The iterable is not released here.  The unwinder restores r13 to the
    ; pre-instruction value stack depth, where VPOP_VAL had not yet taken the
    ; iterable off, so the unwind owns that reference.
    leave
    jmp eval_exception_unwind

.extend_type_error:
    ; LIST_EXTEND is what `*x` compiles to in a display and in a call with
    ; more than one positional group, and CPython words its refusal by the
    ; SYNTAX rather than by the opcode: "Value after * must be an iterable,
    ; not int".  list.extend() the method keeps its own message, which is a
    ; different one again.
    mov rsi, [rbp - LE_TYPE]
    CSTRING rdi, `Value after * must be an iterable, not \x01`
    jmp raise_type_error_with_typename
END_FUNC op_list_extend

;; ============================================================================
;; op_is_op(ecx=invert, stack: left, right) -> DISPATCH (pushes bool)
;;
;; ecx = 0 for 'is', 1 for 'is not'
;; Pop right, pop left, push True/False.
;; ============================================================================
DEF_FUNC_BARE op_is_op
    mov r8d, ecx               ; the invert flag

    VPOP rsi                   ; right
    VPOP rdi                   ; left

    ; A Value is a canonical bit pattern, so identity is raw 64-bit equality:
    ; pointers, SmallInt immediates, and float bit patterns each have distinct
    ; encodings with no tag unpacking required.
    xor eax, eax
    cmp rdi, rsi
    sete al

    ; Release both.  DECREF_V reaches obj_dealloc, which clobbers every
    ; caller-saved register, so the answer and the operands go on the machine
    ; stack -- four slots, an even number, because rsp is 16-byte aligned on
    ; entry to a handler.
    push rax
    push r8
    push rdi                   ; left
    push rsi                   ; right
    mov rdi, rsi
    DECREF_V_LEAF rdi, rdx
    add rsp, 8                 ; the right operand, released
    pop rdi                    ; the left
    DECREF_V_LEAF rdi, rdx
    pop r8
    pop rax

    ; Invert if 'is not'
    xor eax, r8d

    ; Push bool result (immortal singletons — no INCREF needed)
    extern bool_true
    extern bool_false
    VPUSH_BOOL rax
    DISPATCH
END_FUNC op_is_op

;; ============================================================================
;; op_contains_op(ecx=invert, stack: left, right) -> DISPATCH (pushes bool)
;;
;; ecx = 0 for 'in', 1 for 'not in'
;; Stack: right (container), left (value)
;; Pop right (container), pop left (value to find).
;; ============================================================================
DEF_FUNC_BARE op_contains_op
    PUBLISH_FRAME
    ; The shape `in` almost always has: a container with an sq_contains, which
    ; is every builtin one -- set, frozenset, dict, list, tuple, str, bytes.
    ;
    ; Both operands are already Values on the stack, and sq_contains takes a
    ; Value, so nothing here needs unpacking or repacking.  The protocol below
    ; keeps the __contains__ and iteration fallbacks and the error wording, and
    ; reaches them having touched neither r13 nor rcx.
    mov rsi, [r13 - 8]              ; the container
    V_TEST_PTR rsi, rax
    ja .contains_generic
    mov rax, [rsi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .contains_generic
    mov rax, [rax + PySequenceMethods.sq_contains]
    test rax, rax
    jz .contains_generic

    mov rdi, rsi                    ; the container
    mov rsi, [r13 - 16]             ; the value to find
    mov r14d, ecx                   ; invert flag in free callee-saved scratch
    call rax
    movsxd rax, eax
    ERR_M1_JUMP
    ; Carry (result ^ invert) in r14d across the two releases below.
    xor r14d, eax

    mov rdi, [r13 - 8]              ; container (verified heap ptr above)
    DECREF_OBJ_VM rdi, rdx
    mov rdi, [r13 - 16]
    DECREF_V_VM rdi, rdx
    sub r13, 16

    VPUSH_BOOL r14
    DISPATCH

.contains_generic:
    mov r8d, ecx               ; save invert flag

    VPOP rsi                   ; rsi = right (container Value)
    VPOP rdi                   ; rdi = left (value to find Value)

    ; 32-byte push layout (16-byte aligned): [rsp+0]=right, [rsp+8]=left, [rsp+16]=invert
    sub rsp, 8                 ; alignment pad
    push r8                    ; [rsp + CN_INV] = invert
    push rdi                   ; [rsp + CN_LEFT] = left Value
    push rsi                   ; [rsp + CN_RIGHT] = right Value

    ; Check sq_contains
    V_TEST_PTR rsi, rax
    ja .contains_type_error
    mov rax, [rsi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .contains_error
    mov rax, [rax + PySequenceMethods.sq_contains]
    test rax, rax
    jz .contains_error

    ; Call sq_contains(container, value Value) -> 0/1
    mov rdi, [rsp + CN_RIGHT]  ; container
    mov rsi, [rsp + CN_LEFT]   ; value Value
    call rax
    movsxd rax, eax
    ERR_M1_JUMP
    push rax                   ; save result (+16 with pad)
    sub rsp, 8

    ; DECREF both
    mov rdi, [rsp + 16 + CN_RIGHT]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + 16 + CN_LEFT]
    DECREF_V_VM rdi, rsi
    add rsp, 8
    pop rax                    ; result
    mov rcx, [rsp + CN_INV]    ; invert
    add rsp, CN_SIZE

    ; Invert if 'not in'
    xor eax, ecx

    ; Push bool
    test eax, eax
    jz .contains_false
    lea rax, [rel bool_true]
    jmp .contains_push
.contains_false:
    lea rax, [rel bool_false]
.contains_push:
    VPUSH_PTR rax
    DISPATCH

.contains_error:
    ; Try __contains__ on heaptype
    mov rdi, [rsp + CN_RIGHT] ; container
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .contains_iter_fallback

    extern dunder_contains
    mov rdi, [rsp + CN_RIGHT] ; container = self
    mov rsi, [rsp + CN_LEFT]  ; value = other Value
    lea rdx, [rel dunder_contains]
    call dunder_call_2          ; err: 0, absent or raised, goes to .contains_check_blocked
    test rax, rax
    jz .contains_check_blocked

    ; Convert result to boolean (obj_is_true)
    push rax                   ; save result Value (+16 with pad)
    sub rsp, 8
    mov rdi, rax
    extern obj_richcompare_bool
    call obj_is_true
    ERR_M1_JUMP                 ; __bool__ or __len__ raised
    mov [rsp], rax             ; save truthiness in pad slot across DECREF_V
    mov rdi, [rsp + 8]         ; result Value
    DECREF_V_VM rdi, rsi
    pop rax                    ; truthiness
    add rsp, 8                 ; discard saved result

    ; Continue with result in eax — DECREF operands
    push rax                   ; +16 with pad
    sub rsp, 8
    mov rdi, [rsp + 16 + CN_RIGHT]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + 16 + CN_LEFT]
    DECREF_V_VM rdi, rsi
    add rsp, 8
    pop rax
    mov rcx, [rsp + CN_INV]
    add rsp, CN_SIZE
    xor eax, ecx
    test eax, eax
    jz .contains_false
    lea rax, [rel bool_true]
    jmp .contains_push

.contains_check_blocked:
    ; dunder_call_2 answers NULL both for "no __contains__" and for
    ; "__contains__ is None".  In Python the second explicitly disables the
    ; protocol, so it is a TypeError rather than licence to iterate.
    mov rdi, [rsp + CN_RIGHT]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel dunder_contains]
    call dunder_lookup
    test rax, rax               ; owned Value; 0 is the miss
    jz .contains_iter_fallback  ; genuinely not defined
    IS_NONE rax, rcx
    je .contains_type_error
    DECREF_V_VM rax, rcx

.contains_iter_fallback:
    ; Fallback: iterate container via tp_iter, compare each element
    mov rdi, [rsp + CN_RIGHT]   ; container (already verified ptr)
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iter]
    test rax, rax
    jz .contains_getitem_fallback
    call rax                     ; tp_iter(container) → iterator
    ERR_PENDING_JUMP
    test rax, rax
    jz .contains_getitem_fallback
    mov rcx, [r15 + ThreadState.current_exception]
    push rcx                     ; what was in flight before the loop
    push rax                     ; save iterator (+16 shift, still 16-aligned)

.contains_iter_loop:
    ; Call tp_iternext(iterator) → rax = Value or NULL (0)
    mov rdi, [rsp]              ; iterator
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .contains_iter_not_found  ; NULL = exhausted

    ; Identity check: same Value bits → found
    cmp rax, [rsp + 16 + CN_LEFT]
    je .contains_iter_found_decref

    ; Value equality via obj_richcompare_bool(elem, left, PY_EQ)
    push rax                     ; save elem Value (+16 with pad)
    sub rsp, 8
    mov rdi, rax
    mov rsi, [rsp + 32 + CN_LEFT]
    mov edx, 2                   ; PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    add rsp, 8
    pop rdi                      ; elem Value
    test eax, eax
    jl .contains_iter_eq_raised
    test eax, eax
    jnz .contains_iter_found_decref_rdi
    DECREF_V_VM rdi, rsi
    jmp .contains_iter_loop

.contains_iter_eq_raised:
    ; __eq__ raised.  Drop the element and the iterator and let the pending
    ; exception through rather than answering False.
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp]               ; iterator (the unwinder resets rsp)
    call obj_decref
    jmp eval_exception_unwind

.contains_iter_raised:
    jmp eval_exception_unwind

.contains_iter_found_decref:
    mov rdi, rax
.contains_iter_found_decref_rdi:
    DECREF_V_VM rdi, rsi

.contains_iter_found:
    ; DECREF iterator: read, not popped, so the call stays aligned
    mov rdi, [rsp]               ; iterator
    call obj_decref
    add rsp, 16                  ; the iterator and the saved exception
    mov eax, 1                   ; found
    jmp .contains_iter_result

.contains_iter_not_found:
    ; DECREF iterator: read, not popped, so the call stays aligned
    mov rdi, [rsp]               ; iterator
    call obj_decref
    add rsp, 8                   ; the iterator
    mov rcx, [r15 + ThreadState.current_exception]
    test rcx, rcx
    jz .contains_iter_nf_done
    cmp rcx, [rsp]
    jne .contains_iter_raised
.contains_iter_nf_done:
    add rsp, 8                   ; the saved exception
    xor eax, eax                ; not found

.contains_iter_result:
    ; DECREF operands
    push rax                     ; +16 with pad
    sub rsp, 8
    mov rdi, [rsp + 16 + CN_RIGHT]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + 16 + CN_LEFT]
    DECREF_V_VM rdi, rsi
    add rsp, 8
    pop rax
    mov rcx, [rsp + CN_INV]
    add rsp, CN_SIZE
    xor eax, ecx
    test eax, eax
    jz .contains_false
    lea rax, [rel bool_true]
    jmp .contains_push

.contains_getitem_fallback:
    ; Fallback: iterate via __getitem__(0), __getitem__(1), ... until IndexError
    mov rdi, [rsp + CN_RIGHT]   ; already verified ptr
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .contains_type_error
    ; Probe __getitem__ exists by trying index 0.  [rsp + 8] = index counter,
    ; [rsp] = DUNDER_EXC_SAVE snapshot (reuses the alignment slot).
    push qword 0                 ; index counter at [rsp + 8]
    DUNDER_EXC_SAVE rax
    push rax                     ; exc snapshot at [rsp] (+16 shift total)

.contains_gi_loop:
    mov rdi, [rsp + 16 + CN_RIGHT]  ; container
    mov rsi, [rsp + 8]              ; index (i64)
    V_PACK_I64 rsi, rcx
    lea rdx, [rel dunder_getitem]
    call dunder_call_2          ; err: 0, absent or raised, goes to .contains_gi_null_result
    test rax, rax
    jz .contains_gi_null_result
    ; Check for exception (IndexError = stop)
    EXC_RAISED_SINCE [rsp], rcx, .contains_gi_check_exc
    jmp .contains_gi_got_elem

.contains_gi_null_result:
    EXC_RAISED_SINCE [rsp], rcx, .contains_gi_check_exc
    ; First call with index 0: if no exception and NULL, dunder not found
    cmp qword [rsp + 8], 0
    je .contains_gi_no_dunder
    ; For index > 0, NULL without exception means iteration done
    add rsp, 16
    xor eax, eax
    jmp .contains_iter_result

.contains_gi_got_elem:
    ; Got element Value in rax. Compare with search value.
    cmp rax, [rsp + 16 + CN_LEFT]
    je .contains_gi_found_decref_rax

    push rax                     ; save elem Value (+16 with pad)
    sub rsp, 8
    mov rdi, rax
    mov rsi, [rsp + 32 + CN_LEFT]
    mov edx, 2                   ; PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    add rsp, 8
    pop rdi                      ; elem Value
    test eax, eax
    jl .contains_gi_eq_raised
    test eax, eax
    jnz .contains_gi_found_decref_rdi
    DECREF_V_VM rdi, rsi
    inc qword [rsp + 8]          ; index++
    jmp .contains_gi_loop

.contains_gi_eq_raised:
    DECREF_V_VM rdi, rsi
    add rsp, 16
    jmp eval_exception_unwind

.contains_gi_found_decref_rax:
    mov rdi, rax
.contains_gi_found_decref_rdi:
    DECREF_V_VM rdi, rsi
    add rsp, 16                  ; pop index counter + pad
    mov eax, 1
    jmp .contains_iter_result

.contains_gi_check_exc:
    ; Exception raised. If IndexError → not found. Otherwise re-raise.
    extern exc_IndexError_type
    mov rax, [r15 + ThreadState.current_exception]
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel exc_IndexError_type]
    cmp rcx, rdx
    jne .contains_gi_reraise
    ; IndexError: clear exception and return not found
    mov rdi, rax
    mov qword [r15 + ThreadState.current_exception], 0
    call obj_decref
    add rsp, 16                  ; pop index counter + pad
    xor eax, eax
    jmp .contains_iter_result

.contains_gi_reraise:
    add rsp, 16                  ; pop index counter + pad
    jmp eval_exception_unwind

.contains_gi_no_dunder:
    add rsp, 16                  ; pop index counter + pad
    ; Fall through to type error

.contains_type_error:
    mov rdi, [rsp + CN_RIGHT]
    CSTRING rsi, "argument of type '"
    CSTRING rdx, "' is not iterable"
    extern raise_typed_message
    call raise_typed_message
END_FUNC op_contains_op

;; ============================================================================
;; op_build_slice(ecx=argc, stack: start, stop[, step]) -> DISPATCH (slice)
;;
;; arg = 2: pop stop, pop start, step=None
;; arg = 3: pop step, pop stop, pop start
;; ============================================================================
DEF_FUNC_BARE op_build_slice
    PUBLISH_FRAME
    cmp ecx, 3
    je .bs_three

    ; arg=2: TOS=stop, TOS1=start
    VPOP rsi                   ; stop Value
    VPOP rdi                   ; start Value
    push rdi                   ; save start
    push rsi                   ; save stop (2 pushes = 16-aligned)
    LOAD_NONE rdx    ; step = None
    call slice_new
    push rax
    sub rsp, 8                 ; 16-align across DECREF_V
    mov rdi, [rsp + 16]        ; stop
    DECREF_V_VM rdi, rcx
    mov rdi, [rsp + 24]        ; start
    DECREF_V_VM rdi, rcx
    add rsp, 8
    pop rax
    add rsp, 16
    VPUSH rax
    DISPATCH

.bs_three:
    ; arg=3: TOS=step, TOS1=stop, TOS2=start
    VPOP rdx                   ; step Value
    VPOP rsi                   ; stop Value
    VPOP rdi                   ; start Value
    sub rsp, 8                 ; pad for 16-alignment with 3 pushes
    push rdi                   ; start
    push rsi                   ; stop
    push rdx                   ; step
    call slice_new
    push rax
    sub rsp, 8                 ; 16-align across DECREF_V
    mov rdi, [rsp + 16]        ; step
    DECREF_V_VM rdi, rcx
    mov rdi, [rsp + 24]        ; stop
    DECREF_V_VM rdi, rcx
    mov rdi, [rsp + 32]        ; start
    DECREF_V_VM rdi, rcx
    add rsp, 8
    pop rax
    add rsp, 32
    VPUSH rax
    DISPATCH
END_FUNC op_build_slice

;; ============================================================================
;; op_binary_slice(stack: obj, start, stop) -> DISPATCH (pushes obj[start:stop])
;;
;; Python 3.12: pops stop, start, obj from stack.
;; Creates a slice(start, stop), calls mp_subscript(obj, slice).
;; ============================================================================
DEF_FUNC op_binary_slice, BSLC_FRAME
    ; Fast path: exact ASCII str with SmallInt or None start/stop bounds.
    ; Skips PySliceObject allocation, GC track/untrack, and mp_subscript.
    mov rax, [r13 - 24]             ; obj
    V_TEST_PTR rax, rcx
    ja .bslc_slow
    extern str_type
    lea rcx, [rel str_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .bslc_slow
    mov r8, [rax + PyStrObject.ob_size]
    cmp r8, [rax + PyStrObject.ob_length]
    jne .bslc_slow                  ; non-ASCII: fall through to str_getslice

    ; Decode start ([r13 - 16]) -> rdi in [0..len]
    mov rdi, [r13 - 16]
    V_IS_INT rdi, rcx
    jae .bslc_start_int
    LOAD_NONE rcx
    cmp rdi, rcx
    jne .bslc_slow
    xor edi, edi
    jmp .bslc_check_stop
.bslc_start_int:
    V_TO_I64 rdi
    test rdi, rdi
    jns .bslc_start_hi
    add rdi, r8
    jns .bslc_check_stop
    xor edi, edi
    jmp .bslc_check_stop
.bslc_start_hi:
    cmp rdi, r8
    jle .bslc_check_stop
    mov rdi, r8

.bslc_check_stop:
    ; Decode stop ([r13 - 8]) -> rsi in [0..len]
    mov rsi, [r13 - 8]
    V_IS_INT rsi, rcx
    jae .bslc_stop_int
    LOAD_NONE rcx
    cmp rsi, rcx
    jne .bslc_slow
    mov rsi, r8
    jmp .bslc_have_bounds
.bslc_stop_int:
    V_TO_I64 rsi
    test rsi, rsi
    jns .bslc_stop_hi
    add rsi, r8
    jns .bslc_have_bounds
    xor esi, esi
    jmp .bslc_have_bounds
.bslc_stop_hi:
    cmp rsi, r8
    jle .bslc_have_bounds
    mov rsi, r8

.bslc_have_bounds:
    ; rax = exact ASCII str, r8 = len, rdi = start, rsi = stop.
    ; start and stop are SmallInt or immortal None (no DECREF required).
    sub rsi, rdi                    ; rsi = slice_len
    jle .bslc_str_empty
    cmp rsi, 1
    je .bslc_str_one
    cmp rsi, r8
    je .bslc_str_full

    ; Substring of length >= 2 (or 1-byte raw non-ASCII): allocate via str_new_slice.
.bslc_str_alloc:
    PUBLISH_FRAME
    mov [rbp - BSLC_OBJ], rax
    mov rdx, rsi                    ; arg3 = byte length
    mov rsi, rdi                    ; arg2 = byte start
    mov rdi, rax                    ; arg1 = parent str
    extern str_new_slice
    call str_new_slice
    sub r13, 16                     ; drop stop, start
    mov [r13 - 8], rax              ; replace obj with result
    mov rdi, [rbp - BSLC_OBJ]
    DECREF_OBJ_VM rdi, rcx
    leave
    DISPATCH

.bslc_str_one:
    ; 1-byte ASCII slice: return immortal str_char_table singleton (pure leaf).
    movzx ecx, byte [rax + PyStrObject.data + rdi]
    test cl, 0x80
    jnz .bslc_str_alloc
    shl rcx, 6                      ; * STR_CHAR_STRIDE (64)
    extern str_char_table
    lea rdx, [rel str_char_table]
    add rdx, rcx
    sub r13, 16
    mov [r13 - 8], rdx
    DECREF_OBJ_LEAF rax, rcx
    leave
    DISPATCH

.bslc_str_full:
    ; Full slice s[:] of exact str returns s itself (already owned on stack).
    sub r13, 16
    leave
    DISPATCH

.bslc_str_empty:
    PUBLISH_FRAME
    mov [rbp - BSLC_OBJ], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call str_new_slice
    sub r13, 16
    mov [r13 - 8], rax
    mov rdi, [rbp - BSLC_OBJ]
    DECREF_OBJ_VM rdi, rcx
    leave
    DISPATCH

.bslc_slow:
    PUBLISH_FRAME

    ; Pop stop (TOS), start (TOS1), obj (TOS2)
    VPOP rsi                   ; stop Value
    VPOP rdi                   ; start Value
    mov [rbp - BSLC_START], rdi
    mov [rbp - BSLC_STOP], rsi
    VPOP rax                   ; obj Value
    mov [rbp - BSLC_OBJ], rax

    ; Create slice(start, stop, None)
    LOAD_NONE rdx
    call slice_new
    mov [rbp - BSLC_SLICE], rax

    ; Call mp_subscript(obj, slice)
    mov rdi, [rbp - BSLC_OBJ]
    V_TEST_PTR rdi, rcx
    ja .bslc_not_subscriptable
    mov rsi, rax               ; slice Value
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .bslc_try_dunder
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .bslc_try_dunder
    call rax
    ERR_NULL_JUMP

.bslc_have_result:
    push rax
    sub rsp, 8                 ; 16-align across DECREF_V

    mov rdi, [rbp - BSLC_SLICE]
    DECREF_OBJ_VM rdi, rcx
    mov rdi, [rbp - BSLC_START]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - BSLC_STOP]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - BSLC_OBJ]
    DECREF_V_VM rdi, rcx

    add rsp, 8
    pop rax
    VPUSH rax
    leave
    DISPATCH

.bslc_try_dunder:
    ; A user class defines __getitem__ instead of filling mp_subscript.
    mov rdi, [rbp - BSLC_OBJ]
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .bslc_not_subscriptable
    mov rsi, [rbp - BSLC_SLICE]
    lea rdx, [rel dunder_getitem]
    call dunder_call_2          ; err: 0, absent or raised, goes to .bslc_not_subscriptable
    test rax, rax
    jz .bslc_not_subscriptable
    jmp .bslc_have_result

.bslc_not_subscriptable:
    RAISE exc_TypeError_type, "object is not subscriptable"
END_FUNC op_binary_slice

;; ============================================================================
;; op_store_slice(stack: value, obj, start, stop) -> DISPATCH (obj[start:stop]=v)
;;
;; Python 3.12: pops stop, start, obj, value from stack.
;; ============================================================================
DEF_FUNC op_store_slice, SSLC_FRAME
    PUBLISH_FRAME

    ; Pop stop (TOS), start (TOS1), obj (TOS2), value (TOS3)
    VPOP rsi                   ; stop Value
    VPOP rdi                   ; start Value
    mov [rbp - SSLC_START], rdi
    mov [rbp - SSLC_STOP], rsi
    VPOP rax                   ; obj Value
    mov [rbp - SSLC_OBJ], rax
    VPOP rax                   ; value Value
    mov [rbp - SSLC_VAL], rax

    ; Create slice(start, stop, None)
    LOAD_NONE rdx
    call slice_new
    mov [rbp - SSLC_SLICE], rax

    ; Call mp_ass_subscript(obj, slice, value)
    mov rdi, [rbp - SSLC_OBJ]
    V_TEST_PTR rdi, rcx
    ja .sslc_no_ass
    mov rsi, rax               ; slice Value
    mov rdx, [rbp - SSLC_VAL]  ; value Value
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .sslc_try_dunder
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .sslc_try_dunder
    call rax
    movsxd rax, eax
    ERR_M1_JUMP

.sslc_stored:

    mov rdi, [rbp - SSLC_SLICE]
    DECREF_OBJ_VM rdi, rcx
    mov rdi, [rbp - SSLC_START]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - SSLC_STOP]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - SSLC_OBJ]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - SSLC_VAL]
    DECREF_V_VM rdi, rcx

    leave
    DISPATCH

.sslc_try_dunder:
    ; A user class defines __setitem__ instead of filling mp_ass_subscript.
    mov rdi, [rbp - SSLC_OBJ]
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .sslc_no_ass
    mov rsi, [rbp - SSLC_SLICE]
    mov rdx, [rbp - SSLC_VAL]
    extern dunder_call_3
    lea rcx, [rel dunder_setitem]
    call dunder_call_3
    ERR_PENDING_JUMP
    jmp .sslc_stored

.sslc_no_ass:
    RAISE exc_TypeError_type, "object does not support slice assignment"
END_FUNC op_store_slice

;; ============================================================================
;; op_map_add(ecx=pos, stack: ..., key, val) -> DISPATCH (inserts key:val)
;;
;; MAP_ADD (147): used by dict comprehensions
;; TOS = value, TOS1 = key
;; dict is at stack[-(ecx+2)] relative to current TOS (before pops)
;; ============================================================================
DEF_FUNC_BARE op_map_add
    PUBLISH_FRAME

    VPOP rdx                   ; rdx = owned value Value (TOS)
    VPOP rsi                   ; rsi = owned key Value (TOS1)

    ; dict is at stack[-(ecx)] after the 2 pops
    neg rcx
    shl rcx, 3                ; -ecx * 8
    mov rdi, [r13 + rcx]      ; rdi = dict

    ; Steal-on-success: on -1, unwinder releases both stack slots (Rule A).
    call dict_set_steal_kv
    ERR_M1_JUMP

    DISPATCH
END_FUNC op_map_add

;; clone_empty_unpack_dict(rdi = target dict, rsi = exact source dict) -> eax = handled
;; Clone an empty, unshared destination while no concurrent mutation is possible.
DEF_FUNC_LOCAL clone_empty_unpack_dict, 8  ; + 1 push = 16, 16-aligned
    push rbx
    xor eax, eax
    cmp byte [rel rt_threaded], 0
    jne .out
    cmp qword [rdi + PyDictObject.ob_size], 0
    jne .out
    cmp dword [rdi + PyDictObject.dk_flags], 0
    jne .out
    cmp qword [rsi + PyDictObject.ob_size], 0
    je .handled
    mov rbx, rdi
    extern dict_clone_tables
    call dict_clone_tables
    test eax, eax
    jz .handled
    cmp qword [rbx - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .handled
    mov rdi, rbx
    extern gc_track
    call gc_track
.handled:
    mov eax, 1
.out:
    pop rbx
    leave
    ret
END_FUNC clone_empty_unpack_dict

;; ============================================================================
;; op_dict_update(ecx=pos, stack: ..., mapping) -> DISPATCH (updates dict)
;;
;; DICT_UPDATE (165): dict.update(mapping)
;; TOS = mapping, dict at stack[-(ecx+1)] after pop
;; Pop TOS, merge all key:value pairs into dict.
;; ============================================================================

DU_SOURCE   equ 24
DU_DICT     equ 32
DU_SRC      equ 40          ; the source dict; entries and the bound are read
                            ;   from it every turn, never cached
DU_KEYV     equ 48          ; key and value, held across dict_set: both are
DU_VALV     equ 56          ;   borrowed from a table user code can empty
DU_ORIGN    equ 64          ; the source's dk_nentries when the walk started
DEF_FUNC op_dict_update
    PUBLISH_FRAME
    push rbx
    push r14                   ; extra callee-saved
    sub rsp, 64                ; locals + alignment

    VPOP rsi                   ; rsi = mapping Value to merge from
    V_TEST_PTR rsi, rax
    ja .du_name_it             ; an int or a float is not a mapping either
    mov [rbp - DU_SOURCE], rsi

    ; dict is at stack[-(ecx)] after pop (payload slots)
    neg rcx
    shl rcx, 3                ; -ecx * 8
    mov rdi, [r13 + rcx]
    mov [rbp - DU_DICT], rdi          ; target dict

    ; A real dict takes the dense walk below.  Anything else is read the way
    ; dict.update reads it -- through keys() and indexing -- which is the same
    ; resolution DICT_MERGE reaches for `f(**m)`, and the same one CPython's
    ; BUILD_MAP/DICT_UPDATE pair makes.  Gating on "must be a dict" meant
    ; `{**os.environ, 'K': v}`, which is how a child environment is built, was
    ; a TypeError.
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rdx, .du_mapping

    lea rdx, [rel dict_type]
    cmp [rsi + PyObject.ob_type], rdx
    jne .du_reserve
    mov rdi, [rbp - DU_DICT]
    cmp qword [rdi + PyDictObject.ob_size], 0
    jne .du_reserve
    push rsi
    call clone_empty_unpack_dict
    pop rsi
    test eax, eax
    jnz .du_done

.du_reserve:
    ; Iterate over the source's DENSE array, with room taken once.
    mov rdi, [rbp - DU_DICT]
    push rsi                    ; ONE push: these handlers carve an odd frame,
                                ; so a single push is what re-aligns the call
    mov rsi, [rsi + PyDictObject.ob_size]
    call dict_reserve
    pop rsi
    mov [rbp - DU_SRC], rsi
    mov rax, [rsi + PyDictObject.dk_nentries]
    mov [rbp - DU_ORIGN], rax
    xor ebx, ebx              ; index

.du_loop:
    mov r10, [rbp - DU_SRC]
    OBJ_LOCK r10
    cmp rbx, [r10 + PyDictObject.dk_nentries]
    jge .du_unlock_done

    ; Check if entry has a key and pin both under OBJ_LOCK
    mov rax, [r10 + PyDictObject.entries]
    imul rcx, rbx, DictEntry_size
    add rax, rcx
    mov rsi, [rax + DictEntry.key]
    test rsi, rsi
    jz .du_unlock_next
    mov rdx, [rax + DictEntry.value]

    mov [rbp - DU_KEYV], rsi
    mov [rbp - DU_VALV], rdx
    INCREF_V_VM rsi, rcx
    INCREF_V_VM rdx, rcx
    OBJ_UNLOCK r10

    ; dict_set(target, key, value)
    push rbx
    mov rdi, [rbp - DU_DICT]
    call dict_set
    ERR_M1_JUMP
    pop rbx
    push rbx
    mov rdi, [rbp - DU_KEYV]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - DU_VALV]
    DECREF_V_VM rdi, rcx
    pop rbx

    ; And say so.  CPython's dict_merge compares the source's dk_nentries
    ; against what it was after every insert, with this wording.
    mov rax, [rbp - DU_SRC]
    mov rax, [rax + PyDictObject.dk_nentries]
    cmp rax, [rbp - DU_ORIGN]
    jne .du_mutated
    jmp .du_next

.du_unlock_next:
    OBJ_UNLOCK r10
.du_next:
    inc rbx
    jmp .du_loop

.du_unlock_done:
    OBJ_UNLOCK r10
.du_done:
    ; DECREF the mapping.  The pad is the alignment: the loop above reaches
    ; its calls one push deep, so the frame is sized for that, and a call made
    ; at depth zero is the odd one out.
    mov rdi, [rbp - DU_SOURCE]
    push rdi
    call obj_decref
    pop rdi

    add rsp, 64
    pop r14
    pop rbx
    leave
    DISPATCH

.du_mapping:
    ; This handler carves an odd frame, so everything below it calls eight
    ; bytes out without a pad -- the same reason the dense walk above pushes
    ; one.  `leave` puts rsp back, so no exit has to undo this.
    sub rsp, 8
    ; `{**x}` wants a MAPPING.  dict.update also takes a sequence of pairs,
    ; and letting it have that here would make `{**"ab"}` a ValueError about
    ; element lengths where CPython says the str is not a mapping -- so the
    ; keys() test is made first, as DICT_MERGE makes it.
    CSTRING rdi, "keys"
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - DU_SOURCE]
    mov rsi, rbx
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov r14, rax
    mov rdi, rbx
    call obj_decref
    test r14, r14
    jz .du_keys_missing
    ; A Value, so DECREF_V: obj_decref writes through what it is handed, and
    ; `class M: keys = 1` then `{**M()}` decremented address 1.
    DECREF_V_VM r14, rcx           ; the bound keys, wanted only as a test

    ; dict_method_update(args, nargs) with args = [target, source].  It owns
    ; how a mapping is read -- keys() and indexing -- so that is not repeated.
    sub rsp, 16
    mov rax, [rbp - DU_DICT]
    mov [rsp], rax
    mov rax, [rbp - DU_SOURCE]
    mov [rsp + 8], rax
    ; kw_names_pending belongs to whatever CALL is in flight; dict.update
    ; consumes it, so park it across the call rather than letting the callee
    ; eat a keyword tuple that is not its own.
    mov rbx, [r15 + ThreadState.kw_names_pending]
    mov qword [r15 + ThreadState.kw_names_pending], 0
    mov rdi, rsp
    mov esi, 2
    extern dict_method_update
    call dict_method_update
    mov [r15 + ThreadState.kw_names_pending], rbx
    add rsp, 16
    ERR_NULL .du_propagate
    DECREF_V_VM rax, rcx           ; update() answers None
    ; And the SOURCE, whose reference came off the stack with the pop.  The
    ; dense walk above releases it at .du_done and this arm did not, so every
    ; `{**m}` over anything but a dict pinned the mapping: five of them took a
    ; refcount from 2 to 7.  Only this exit needs it -- an unwind releases what
    ; the frame was holding, which is why the refusal below does not.
    mov rdi, [rbp - DU_SOURCE]
    DECREF_V_VM rdi, rcx
    add rsp, 72                 ; 64 + the alignment pad taken at .du_mapping
    pop r14
    pop rbx
    leave
    DISPATCH

.du_keys_missing:
    ; obj_getattr_opt answers 0 both for "there is no keys" and for "looking
    ; for it raised", so the two have to be told apart here: a `keys` property
    ; that raises is not a report that the object is not a mapping.
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .du_propagate
    jmp .du_not_mapping

.du_propagate:
    add rsp, 72                 ; as above: rbx is the bytecode IP, so the
    pop r14                     ; pops must come off at the right depth
    pop rbx
    leave
    jmp eval_exception_unwind

.du_mutated:
    extern exc_RuntimeError_type
    RAISE exc_RuntimeError_type, "dict mutated during update"

.du_not_mapping:
    ; CPython's wording for `{**x}` where x has no keys().
    mov rsi, [rbp - DU_SOURCE]
.du_name_it:
    CSTRING rdi, `'\x01' object is not a mapping`
    jmp raise_type_error_with_name

END_FUNC op_dict_update

;; ============================================================================
;; op_dict_merge(ecx=pos, stack: ..., mapping) -> DISPATCH (merges **kwargs)
;;
;; DICT_MERGE (164): like DICT_UPDATE but raises TypeError on duplicate keys
;; Used for f(**a, **b) — duplicate keys across ** spreads are errors.
;; ============================================================================

DM_SOURCE   equ 24
DM_DICT     equ 32
DM_SRC      equ 40          ; the source dict; see DU_SRC above
DM_KEYV     equ 48          ; key and value, held across dict_get/dict_set
DM_VALV     equ 56
DM_ORIGN    equ 64          ; the source's dk_nentries when the walk started
DM_FUNC     equ 80          ; the callable, for the message
DM_TEMP     equ 88          ; a dict built from a non-dict mapping, or 0
DM_TYPE     equ 96          ; the source's type, for the message
DEF_FUNC op_dict_merge
    PUBLISH_FRAME
    push rbx
    push r14
    ; 64, not 48: the two pushes above put the first slot at [rbp - 24], so
    ; the last one -- DM_TYPE at 72 -- needs 72 - 16 bytes of frame under it.
    ; The parity is unchanged, which is what the handler rule cares about.
    sub rsp, 96

    mov qword [rbp - DM_TEMP], 0

    VPOP rsi                   ; rsi = mapping Value to merge from
    mov [rbp - DM_SOURCE], rsi

    ; The callable sits under the map, the args tuple and its own NULL, which
    ; is where CPython peeks for it: every refusal CALL_FUNCTION_EX makes
    ; names the callable, and this one is made on its behalf.
    mov rax, rcx
    add rax, 2
    neg rax
    shl rax, 3
    mov rax, [r13 + rax]
    mov [rbp - DM_FUNC], rax

    ; ...and the source's TYPE: an immediate int or float has no ob_type to read.
    V_TEST_PTR rsi, rax
    ja .dm_immediate_type
    mov rax, [rsi + PyObject.ob_type]
    mov [rbp - DM_TYPE], rax

    ; dict is at stack[-(ecx)] after pop (payload slots)
    neg rcx
    shl rcx, 3
    mov rdi, [r13 + rcx]
    mov [rbp - DM_DICT], rdi          ; target dict

    ; A dict merges directly.  Anything ELSE with a `keys` is a mapping, and
    ; `f(**mapping)` is legal over one: CPython's DICT_MERGE takes the same
    ; path dict.update() does.  Building a dict from it is what dict.update
    ; would do anyway, and keeps one merge loop rather than two.
    REQUIRE_DICT_TYPE rax, rdx, .dm_try_mapping
.dm_have_dict:

    lea rdx, [rel dict_type]
    cmp [rsi + PyObject.ob_type], rdx
    jne .dm_reserve
    mov rdi, [rbp - DM_DICT]
    cmp qword [rdi + PyDictObject.ob_size], 0
    jne .dm_reserve
    push rsi
    call clone_empty_unpack_dict
    pop rsi
    test eax, eax
    jnz .dm_done

.dm_reserve:
    ; Iterate over the source's DENSE array, with room taken once.
    mov rdi, [rbp - DM_DICT]
    push rsi                    ; ONE push: these handlers carve an odd frame,
                                ; so a single push is what re-aligns the call
    mov rsi, [rsi + PyDictObject.ob_size]
    call dict_reserve
    pop rsi
    mov [rbp - DM_SRC], rsi
    mov rax, [rsi + PyDictObject.dk_nentries]
    mov [rbp - DM_ORIGN], rax
    xor ebx, ebx              ; index

.dm_loop:
    mov r10, [rbp - DM_SRC]
    OBJ_LOCK r10
    cmp rbx, [r10 + PyDictObject.dk_nentries]
    jge .dm_unlock_done

    mov rax, [r10 + PyDictObject.entries]
    imul rcx, rbx, DictEntry_size
    add rax, rcx
    mov rsi, [rax + DictEntry.key]
    test rsi, rsi
    jz .dm_unlock_next
    mov rdx, [rax + DictEntry.value]
    mov [rbp - DM_KEYV], rsi
    mov [rbp - DM_VALV], rdx
    INCREF_V_VM rsi, rcx
    INCREF_V_VM rdx, rcx
    OBJ_UNLOCK r10

    ; Check for duplicate: dict_get(target, key)
    push rbx
    mov rdi, [rbp - DM_DICT]          ; target dict
    call dict_get
    ERR_DICT_GET .dm_loop_fail
    test rax, rax               ; dict_get answers with an owned Value; 0 is the miss
    jz .dm_no_dup
    DECREF_V_VM rax, rcx
    jmp .dm_dup_error           ; key already exists in target
.dm_no_dup:

    ; dict_set(target, key, value)
    pop rbx
    mov rsi, [rbp - DM_KEYV]
    mov rdx, [rbp - DM_VALV]
    push rbx
    mov rdi, [rbp - DM_DICT]
    call dict_set
    ERR_M1 .dm_loop_fail
    pop rbx
    push rbx
    mov rdi, [rbp - DM_KEYV]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - DM_VALV]
    DECREF_V_VM rdi, rcx
    pop rbx

    mov rax, [rbp - DM_SRC]
    mov rax, [rax + PyDictObject.dk_nentries]
    cmp rax, [rbp - DM_ORIGN]
    jne .dm_mutated
    jmp .dm_next

.dm_unlock_next:
    OBJ_UNLOCK r10
.dm_next:
    inc rbx
    jmp .dm_loop

.dm_unlock_done:
    OBJ_UNLOCK r10
.dm_done:
    ; DECREF the mapping.  The pad is the alignment: the loop above reaches
    ; its calls one push deep, so the frame is sized for that, and a call made
    ; at depth zero is the odd one out.
    mov rdi, [rbp - DM_TEMP]
    test rdi, rdi
    jz .dm_no_temp
    push rdi
    call obj_decref
    pop rdi
.dm_no_temp:
    mov rdi, [rbp - DM_SOURCE]
    push rdi
    call obj_decref
    pop rdi

    add rsp, 96
    pop r14
    pop rbx
    leave
    DISPATCH

.dm_try_mapping:
    ; `keys` is what makes something a mapping here, as it is for dict().
    ; The frame is odd (see .dm_done), so this block takes one word for
    ; itself: it aligns every call below, and holds the name meanwhile.
    sub rsp, 8
    CSTRING rdi, "keys"
    call str_from_cstr_heap
    mov [rsp], rax                      ; the name
    mov rdi, [rbp - DM_SOURCE]
    mov rsi, rax
    call obj_getattr_opt                ; err: checked below after releasing name
    mov rbx, rax
    mov rdi, [rsp]
    call obj_decref                     ; the name
    test rbx, rbx
    jnz .dm_have_keys
    add rsp, 8
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .dm_propagate
    jmp .dm_type_error
.dm_have_keys:
    mov rdi, rbx
    DECREF_V_VM rdi, rcx                   ; the bound method; dict() calls it again

    ; dict(source) -- which honours keys() and __getitem__, and raises with
    ; its own wording if the mapping misbehaves halfway.
    sub rsp, 16
    mov rax, [rbp - DM_SOURCE]
    mov [rsp], rax
    extern dict_type_call
    lea rdi, [rel dict_type]
    mov rsi, rsp
    mov edx, 1
    call dict_type_call
    add rsp, 24                         ; the argument slot and the block's word
    ERR_NULL .dm_propagate
    mov [rbp - DM_TEMP], rax
    mov rsi, rax
    jmp .dm_have_dict

.dm_loop_fail:
    pop rbx
    sub rsp, 8                  ; frame is odd; align before DECREF_V_VM
    mov rdi, [rbp - DM_KEYV]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - DM_VALV]
    DECREF_V_VM rdi, rcx
    add rsp, 8
.dm_fail_temp:
    mov rdi, [rbp - DM_TEMP]
    test rdi, rdi
    jz .dm_propagate
    push rdi
    call obj_decref
    pop rdi
.dm_propagate:
    ; Do NOT call PUBLISH_SP_VM: DM_SOURCE was popped from the value stack and
    ; not released, so eval_exception_unwind releases it from disp_sp.
    add rsp, 96
    pop r14
    pop rbx
    leave
    jmp eval_exception_unwind

.dm_mutated:
    extern set_exception
    sub rsp, 8                  ; align before SET_EXC
    SET_EXC exc_RuntimeError_type, "dict mutated during update"
    add rsp, 8
    jmp .dm_fail_temp

.dm_dup_error:
    pop rbx                    ; balance push from before dict_get
    ; The value's reference goes back now; the key's is wanted one line
    ; further on, and goes back after obj_str has read it.
    sub rsp, 8                  ; this handler carves an odd frame
    mov rdi, [rbp - DM_VALV]
    DECREF_V_VM rdi, rcx
    ; CPython names the callable and the key: "f() got multiple values for
    ; keyword argument 'a'".  The key goes through str(), which is what
    ; CPython's %S does, so a non-str key reads as itself rather than
    ; crashing the formatter.
    mov rdi, [rbp - DM_KEYV]            ; still held; the table may be gone
    extern obj_str
    call obj_str                ; err: 0 checked below
    push rax
    push rax                            ; pad
    mov rdi, [rbp - DM_KEYV]
    DECREF_V_VM rdi, rcx
    pop rax
    pop rax
    test rax, rax
    jz .dm_dup_plain
    mov [rbp - DM_TYPE], rax            ; the str, held while it is read
    mov rdi, [rbp - DM_FUNC]
    lea rsi, [rax + PyStrObject.data]
    CSTRING rdx, " got multiple values for keyword argument '"
    CSTRING rcx, "'"
    extern set_callable_arg
    call set_callable_arg
    mov rdi, [rbp - DM_TYPE]
    call obj_decref
    add rsp, 8
    jmp .dm_fail_temp
.dm_dup_plain:
    SET_EXC exc_TypeError_type, "got multiple values for keyword argument"
    add rsp, 8
    jmp .dm_fail_temp

.dm_immediate_type:
    lea rax, [rel int_type]
    V_IS_FLOAT rsi, rdx
    ja .dm_immediate_stored
    lea rax, [rel float_type]
.dm_immediate_stored:
    mov [rbp - DM_TYPE], rax
    jmp .dm_type_error

.dm_type_error:
    mov rdi, [rbp - DM_FUNC]
    mov rsi, [rbp - DM_TYPE]
    mov rsi, [rsi + PyTypeObject.tp_name]
    CSTRING rdx, " argument after ** must be a mapping, not "
    xor ecx, ecx
    extern raise_callable_arg
    jmp raise_callable_arg
END_FUNC op_dict_merge


;; ============================================================================
;; op_kw_names(ecx=consti) -> DISPATCH (sets kw_names_pending)
;;
;; KW_NAMES (172): Store co_consts[arg] as pending kw_names tuple.
;; The next CALL opcode will use this tuple.
;; ============================================================================

DEF_FUNC_BARE op_kw_names
    ; ecx = arg (index into co_consts)
    mov rax, [r15 + ThreadState.eval_co_consts]
    mov rax, [rax + rcx * 8]   ; payload (tuple ptr for kw_names)
    mov [r15 + ThreadState.kw_names_pending], rax
    DISPATCH
END_FUNC op_kw_names

;; ============================================================================
;; op_build_set(ecx=count, stack: items...) -> DISPATCH (pushes set)
;;
;; ecx = count (number of items to pop)
;; Items are on stack bottom-to-top: first item deepest.
;; ============================================================================
extern set_new
extern set_add
extern set_reserve

BSE_COUNT   equ 8
BSE_SET     equ 16
BSE_I       equ 24        ; loop index (in frame so set_add/DECREF_V stay 16-aligned)
DEF_FUNC op_build_set, 24   ; + 0 pushes; a handler is entered ALIGNED, so this is 8 mod 16
    PUBLISH_FRAME

    mov [rbp - BSE_COUNT], rcx           ; save count

    ; Allocate empty set
    call set_new
    mov [rbp - BSE_SET], rax          ; save set

    ; The element count is known, so take the room once.  A twenty-element
    ; literal grew its table twice on the way, rehashing everything each time.
    mov rdi, rax
    mov rsi, [rbp - BSE_COUNT]
    call set_reserve

    ; Pop items and add to set
    mov rcx, [rbp - BSE_COUNT]
    test rcx, rcx
    jz .build_set_done

    ; Calculate base of items on the value stack
    mov rdi, rcx
    shl rdi, 3
    sub r13, rdi               ; pop all items

    mov qword [rbp - BSE_I], 0
.build_set_fill:
    mov rdx, [rbp - BSE_I]
    cmp rdx, [rbp - BSE_COUNT]
    jge .build_set_push
    mov rdi, [rbp - BSE_SET]         ; set
    mov rsi, [r13 + rdx*8]           ; item (owned)
    call set_add_steal
    ERR_M1 .build_set_fail
    inc qword [rbp - BSE_I]
    jmp .build_set_fill

.build_set_fail:
    ; Items 0..i-1 are owned by BSE_SET; release unstolen i..count-1.
    mov rdx, [rbp - BSE_I]
    mov rcx, [rbp - BSE_COUNT]
.build_set_fail_loop:
    cmp rdx, rcx
    jge .build_set_fail_done
    mov rdi, [r13 + rdx*8]
    push rdx
    push rcx
    DECREF_V_VM rdi, rsi
    pop rcx
    pop rdx
    inc rdx
    jmp .build_set_fail_loop
.build_set_fail_done:
    mov rdi, [rbp - BSE_SET]
    call obj_decref
    PUBLISH_SP_VM              ; r13 already popped all count items (Rule B)
    leave
    jmp eval_exception_unwind

.build_set_done:
.build_set_push:
    mov rax, [rbp - BSE_SET]
    VPUSH_PTR rax
    leave
    DISPATCH
END_FUNC op_build_set

;; ============================================================================
;; op_set_add(ecx=pos, stack: ..., val) -> DISPATCH (adds val to set)
;;
;; SET_ADD (146): used by set comprehensions
;; ecx = position (1-based from TOS before the value to add)
;; Pop TOS (value), add to set.
;; ============================================================================
DEF_FUNC_BARE op_set_add
    PUBLISH_FRAME

    ; TOS = owned value to add (steal-on-success; on -1 unwinder frees slot)
    VPOP rsi                   ; rsi = value Value

    ; set is at stack[-(ecx)] after popping
    neg rcx
    shl rcx, 3                ; -ecx * 8
    mov rdi, [r13 + rcx]      ; rdi = set

    call set_add_steal
    ERR_M1_JUMP

    DISPATCH
END_FUNC op_set_add

;; ============================================================================
;; op_set_update(ecx=pos, stack: ..., iterable) -> DISPATCH (updates set)
;;
;; SET_UPDATE (163): set.update(iterable)
;; ecx = position (set at stack[-(ecx)] after pop)
;; Pop TOS (iterable), add each item to set.
;; ============================================================================
SU_SOURCE   equ 24
SU_SET      equ 32
SU_CAP      equ 40
SU_ENTRIES  equ 48
SU_EXC      equ 56        ; current_exception before the iteration started
SU_ITEM     equ 64        ; item payload held across set_add
SU_ITAG     equ 72        ; item tag held across set_add
DEF_FUNC op_set_update
    PUBLISH_FRAME
    push rbx
    push r14
    sub rsp, 72                ; handler is entered 16-byte aligned; push rbp
                               ; + 2 pushes leaves rsp 8 mod 16, so 72 bytes
                               ; restores 16-byte alignment for calls
                               ; locals: [rbp - SU_SOURCE]=set, [rbp - SU_SET]=iterable, [rbp - SU_CAP]=iter, [rbp - SU_ENTRIES]=iter_tag

    ; TOS = iterable
    VPOP rsi                   ; rsi = iterable Value
    mov [rbp - SU_SET], rsi    ; save iterable (also used for error message)
    V_TEST_PTR rsi, rax
    ja .su_type_error

    ; set is at stack[-(ecx)] after popping (payload slots)
    neg rcx
    shl rcx, 3                ; -ecx * 8
    mov rdi, [r13 + rcx]      ; rdi = set
    mov [rbp - SU_SOURCE], rdi          ; save set

    ; Take the room in one step whenever the source can say how big it is.
    ;
    ; A set literal of constants is a FROZENSET in co_consts plus BUILD_SET 0
    ; and SET_UPDATE, so `{1, 2, 3, 4, 5}` arrives here as an empty set and a
    ; five-element source -- and the empty set had to grow from the shared
    ; one-slot table to eight and then to thirty-two, two mallocs and two
    ; rehashes, to hold five ints.  set/frozenset/list/tuple all keep their
    ; element count at ob_size, and none of the four can lie about it.
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_SET_SUBCLASS
    jnz .su_presize
    lea rdx, [rel list_type]
    cmp rax, rdx
    je .su_presize
    lea rdx, [rel tuple_type]
    cmp rax, rdx
    jne .su_sized
.su_presize:
    mov rdi, [rbp - SU_SOURCE]              ; the set being updated
    mov rsi, [rsi + PyDictObject.ob_size]   ; +16 on all four types
    call set_reserve
    mov rsi, [rbp - SU_SET]                 ; the iterable again
.su_sized:

    ; A set or a frozenset is walked slot by slot: its own entry array is
    ; already the list of its elements, so an iterator object would be an
    ; allocation to answer a question the table answers.
    mov rax, [rsi + PyObject.ob_type]
    ; A set or a frozenset -- or a SUBCLASS of either.  Both static types
    ; carry TYPE_FLAG_SET_SUBCLASS and every subclass inherits it, so one
    ; test asks the whole question; the two exact-pointer compares this
    ; replaces sent a subclass down the generic iterator path, where its own
    ; __iter__ was asked.  CPython never asks: PyAnySet_Check sends every one
    ; of them to the table.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_SET_SUBCLASS
    jnz .su_from_set

    ; Generic: get_iterator_opt, which also accepts the legacy __getitem__
    ; protocol.  `{*seq}` compiles to this.
    mov rdi, rsi
    call get_iterator_opt
    ERR_PENDING_JUMP
    test rax, rax
    jz .su_type_error
    mov [rbp - SU_CAP], rax          ; save iterator

    DUNDER_EXC_SAVE [rbp - SU_EXC]
.su_iter_loop:
    mov rdi, [rbp - SU_CAP]          ; iterator
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .su_iter_done

    ; rax = next item Value (owned ref; steal-on-success)
    mov [rbp - SU_ITEM], rax
    mov rdi, [rbp - SU_SOURCE]          ; set
    mov rsi, rax                        ; item Value
    call set_add_steal
    ERR_M1 .su_add_failed
    jmp .su_iter_loop

.su_add_failed:
    mov rdi, [rbp - SU_ITEM]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - SU_CAP]
    call obj_decref
    add rsp, 72
    pop r14
    pop rbx
    leave
    jmp eval_exception_unwind

.su_iter_done:
    ; DECREF iterator (heap ptr)
    mov rdi, [rbp - SU_CAP]
    call obj_decref

    ; NULL is exhaustion or a raise, and only the pending exception tells
    ; them apart: `{*G()}` for a raising __getitem__ built a short set.
    EXC_RAISED_SINCE [rbp - SU_EXC], rcx, .su_iter_raised

    ; DECREF iterable
    mov rdi, [rbp - SU_SET]
    DECREF_V_VM rdi, rsi

    add rsp, 72
    pop r14
    pop rbx
    leave
    DISPATCH

.su_iter_raised:
    ; The iterable is left alone: the unwinder restores r13 to the
    ; pre-instruction depth, where VPOP_VAL had not taken it off.
    add rsp, 72
    pop r14
    pop rbx
    leave
    jmp eval_exception_unwind

.su_from_set:
    ; Iterable is a set or frozenset - iterate entries directly
    mov rax, [rsi + PySetObject.capacity]
    mov [rbp - SU_CAP], rax          ; capacity (reuse slot)
    ; The source is a quarter full at most -- set_resize sizes from the live
    ; count and overshoots by four -- so the capacity is the wrong bound.
    ; r14 counts the live elements down; the capacity stays as the backstop,
    ; because set_add runs __eq__ and __eq__ can mutate the source.
    mov r14, [rsi + PySetObject.ob_size]
    xor ebx, ebx              ; index

.su_set_loop:
    test r14, r14
    jz .su_set_done
    mov r10, [rbp - SU_SET]         ; source set
    OBJ_LOCK r10
    cmp rbx, [r10 + PySetObject.capacity]
    jge .su_set_unlock_done

    mov rax, [r10 + PySetObject.entries]
    lea rcx, [rbx + rbx]      ; SET_ENTRY_SIZE = 16, which two lea reach

    ; Check if entry has a key and pin under OBJ_LOCK
    mov rsi, [rax + rcx*8 + 8]      ; SET_ENTRY_KEY offset = 8
    test rsi, rsi
    jz .su_set_unlock_next
    dec r14
    INCREF_V_VM rsi, rcx
    OBJ_UNLOCK r10

    push rsi
    push rsi                        ; keep 16-byte aligned (odd frame + 2 pushes)
    mov rdi, [rbp - SU_SOURCE]
    call set_add                    ; err: checked below after dropping pinned key
    mov rdi, [rsp]                  ; pinned key
    mov [rsp], rax                  ; set_add's result, across the DECREF_V,
                                    ; with both words still held so the
                                    ; dealloc call it may make is aligned
    DECREF_V_VM rdi, rcx
    pop rax
    pop rcx                         ; the pad
    cmp rax, -1
    je .su_set_add_err
    jmp .su_set_next

.su_set_add_err:
    mov rax, -1
    ERR_M1_JUMP

.su_set_unlock_next:
    OBJ_UNLOCK r10
.su_set_next:
    inc rbx
    jmp .su_set_loop

.su_set_unlock_done:
    OBJ_UNLOCK r10
.su_set_done:
    ; DECREF iterable
    mov rdi, [rbp - SU_SET]
    DECREF_V_VM rdi, rsi

    add rsp, 72
    pop r14
    pop rbx
    leave
    DISPATCH

.su_type_error:
    ; CPython names the type: "'int' object is not iterable", which is what
    ; `{*5}` and `s.update(5)` both say.
    mov rsi, [rbp - SU_SET]
    CSTRING rdi, `'\x01' object is not iterable`
    jmp raise_type_error_with_name
END_FUNC op_set_update

