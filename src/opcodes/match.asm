; opcodes/match.asm - Structural pattern matching and the intrinsics
;
; The MATCH_* family behind `match`, CALL_INTRINSIC_1/2, and the handful of
; introspection opcodes that go with them: GET_LEN, SETUP_ANNOTATIONS,
; LOAD_LOCALS and the LOAD_FROM_DICT_OR_* pair.
;
; Register convention (callee-saved, preserved across handlers):
;   rbx = bytecode instruction pointer (current position in co_code[])
;   r12 = current frame pointer (PyFrame*)
;   r13 = value stack top pointer (Value[], one 64-bit word per slot)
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

section .text.hot

extern dict_get_mro
extern dict_get
extern dict_set
extern async_gen_wrap_value
extern bool_true
extern bool_false
extern int_type
extern float_type
extern raise_exception
extern exc_RuntimeError_type
extern exc_SystemError_type
extern exc_StopIteration_type
extern exc_TypeError_type
extern eval_exception_unwind
extern obj_decref
extern prep_reraise_star
extern tuple_new
extern tuple_type
extern str_type
extern list_type
extern opcode_table

;; Stack layout constants for binary_op / compare_op generic paths.
;; After 4 pushes: right, right_tag, left, left_tag
;; Offsets relative to rsp immediately after the 4 pushes.

;; Stack layout constants for op_build_string (DEF_FUNC, 16 bytes).

;; Stack layout constants for op_send (DEF_FUNC, 48 bytes).

;; Stack layout constants for op_match_keys (DEF_FUNC, 32 bytes).
MK_KEYS    equ 8
MK_SUBJ    equ 16
MK_VALS    equ 24
MK_NKEYS   equ 32
MK_I       equ 40           ; loop index
MK_GETFN   equ 48           ; bound subject.get for non-exact-dict mappings
MK_ARGS    equ 64           ; 2-slot call args [rbp-64], [rbp-56]
MK_FRAME   equ 72           ; + 0 pushes = 72 (+ push rbp = 80, handler aligned)

; --- moved to a sibling file by the split ---

section .text.hot

;; ============================================================================
;; ci_unsupported(const char *prefix, uint32_t sel) -- raise
;; `SystemError: <prefix> N`.  Does not return.
;;
;; The message is built into a static buffer because RAISE takes a literal and
;; the selector is the one thing worth saying.  One process-wide buffer is
;; safe: it is written and handed to raise_exception before anything else can
;; run, and the exception copies it.
;; ============================================================================
section .bss
section .text.hot
;; ci_unsupported(rdi = prefix C-str, esi = selector) -> does not return
DEF_FUNC_BARE_LOCAL ci_unsupported
    TS_LEA r9, ts_errbuf
.cu_copy:
    mov al, [rdi]
    test al, al
    jz .cu_space
    mov [r9], al
    inc rdi
    inc r9
    jmp .cu_copy
.cu_space:
    mov byte [r9], ' '
    inc r9
    mov r10d, 100                       ; the divisor, 100 then 10 then 1
    xor r11d, r11d                      ; a digit has been written
.cu_digit:
    mov eax, esi
    xor edx, edx
    div r10d                            ; eax = digit, edx = what is left
    test eax, eax
    jnz .cu_emit
    test r11d, r11d
    jnz .cu_emit
    cmp r10d, 1
    jne .cu_next
.cu_emit:
    add al, '0'
    mov [r9], al
    inc r9
    mov r11d, 1
.cu_next:
    mov esi, edx
    mov eax, r10d
    xor edx, edx
    mov ecx, 10
    div ecx
    mov r10d, eax
    test r10d, r10d
    jnz .cu_digit
    mov byte [r9], 0
    lea rdi, [rel exc_SystemError_type]
    TS_LEA rsi, ts_errbuf
    call raise_exception
END_FUNC ci_unsupported

;; ============================================================================
;; op_call_intrinsic_1(ecx = sel, stack: arg -> res) -> DISPATCH
;; Call 1-arg intrinsic function.
;;
;; CALL_INTRINSIC_1 (173): arg selects the intrinsic.
;; Pop TOS, call intrinsic, push result.
;; Key intrinsics:
;;   3 = INTRINSIC_STOPITERATION_ERROR (convert StopIteration to RuntimeError)
;;   5 = INTRINSIC_UNARY_POSITIVE (+x)
;;   6 = INTRINSIC_LIST_TO_TUPLE
;; ============================================================================
DEF_FUNC_BARE op_call_intrinsic_1
    PUBLISH_FRAME
    cmp ecx, 1
    je .ci1_print
    cmp ecx, 2
    je .ci1_import_star
    cmp ecx, 3
    je .ci1_stopiter_error
    cmp ecx, 4
    je .ci1_async_gen_wrap
    cmp ecx, 5
    je .ci1_unary_positive
    cmp ecx, 6
    je .ci1_list_to_tuple

    ; PEP 695: 7 = TYPEVAR, 8 = PARAMSPEC, 9 = TYPEVARTUPLE,
    ; 10 = SUBSCRIPT_GENERIC, 11 = TYPEALIAS.  Each takes what is on the stack
    ; and answers the object lib/_typing.py builds from it.
    cmp ecx, 7
    je .ci1_typevar
    cmp ecx, 8
    je .ci1_paramspec
    cmp ecx, 9
    je .ci1_typevartuple
    cmp ecx, 10
    je .ci1_subscript_generic
    cmp ecx, 11
    je .ci1_typealias

    ; Anything else is a real program reaching an intrinsic this interpreter
    ; does not have.  A SystemError naming the selector is what CPython raises
    ; for an intrinsic it cannot dispatch, and it leaves the program able to
    ; report it.  TOS is left where it is: the unwinder empties the stack.
    CSTRING rdi, "CALL_INTRINSIC_1 selector"
    mov esi, ecx
    jmp ci_unsupported

.ci1_typevar:
    CSTRING rdi, "_typevar"
    jmp .ci1_typing_one
.ci1_paramspec:
    CSTRING rdi, "_paramspec"
    jmp .ci1_typing_one
.ci1_typevartuple:
    CSTRING rdi, "_typevartuple"
    jmp .ci1_typing_one
.ci1_subscript_generic:
    CSTRING rdi, "_subscript_generic"
    jmp .ci1_typing_one
;; INTRINSIC_PRINT (arg=1): what makes an interactive statement echo.
;; TOS is the value of a bare expression compiled in "single" mode; it is
;; handed to sys.displayhook, which prints its repr and binds `_`.  The
;; attribute is looked up rather than the builtin called directly, because
;; replacing sys.displayhook is how a program takes the echo over --
;; code.InteractiveInterpreter and IDLE both do.  TOS stays where it is: the
;; POP_TOP that CPython emits after this one drops it.
.ci1_print:
    VPEEK rdi
    push rdi                    ; two pushes: this handler carves no frame
    push rdi
    call intrinsic_display
    pop rdi
    pop rdi
    test eax, eax
    jnz eval_exception_unwind
    DISPATCH

.ci1_typealias:
    CSTRING rdi, "_typealias"
.ci1_typing_one:
    VPOP rsi
    ; Two pushes at each call: this handler carves no frame, so a lone save
    ; leaves the callee 8 out -- and a misaligned call propagates into every
    ; Python frame the interpreter runs beneath it.
    push rsi
    push rsi
    xor edx, edx
    call typing_call
    pop rdi
    pop rdi
    test rax, rax
    jz .ci1_typing_failed
    push rax
    push rax
    DECREF_V_VM rdi, rcx
    pop rax
    pop rax
    VPUSH rax
    DISPATCH
.ci1_typing_failed:
    DECREF_V_VM rdi, rcx
    jmp eval_exception_unwind


;; INTRINSIC_IMPORT_STAR (arg=2): import * from module
;; TOS = module object. Copy module's exported names into frame.locals.
;; If module has __all__, use that list. Otherwise copy all non-underscore names.
IS_SAVED_RBX equ 8      ; the eval-loop bytecode IP, pushed on entry
IS_MOD      equ 16      ; module ptr
IS_MODDICT  equ 24      ; module's __dict__
IS_LOCALS   equ 32      ; frame's locals dict
IS_IDX      equ 40      ; loop index
IS_LIMIT    equ 48      ; capacity or count
IS_ITEMS    equ 56      ; items payload ptr (__all__ path)
IS_ITEM_TAGS equ 64     ; items tag ptr (__all__ path)
IS_SQITEM   equ 72      ; sq_item for an __all__ that is neither list nor tuple
IS_SUBNAME  equ 80      ; the name being imported as a submodule
IS_OWNDICT  equ 88      ; a __dict__ this handler OWNS, or 0.  A module's
                        ; mod_dict is borrowed and needs none of this; an
                        ; object's __dict__ is whatever its type answers with,
                        ; and a property that builds one fresh hands back the
                        ; only reference there is.
IS_FRAME    equ 96      ; sub rsp, 96 (after push rbp + push rbx = 112 total)
; Release the __dict__ this handler took a reference to, if it took one.
%macro IS_DROP_OWNDICT 0
    mov rdi, [rbp - IS_OWNDICT]
    test rdi, rdi
    jz %%none
    mov qword [rbp - IS_OWNDICT], 0
    call obj_decref
%%none:
%endmacro

extern module_type
extern exc_ImportError_type
extern str_from_cstr_heap

.ci1_import_star:
    ; Pop module from TOS (r13 = eval value stack)
    VPOP rdi
    V_TEST_PTR rdi, rsi
    ja .is_done

    ; Set up stack frame
    push rbp
    mov rbp, rsp
    push rbx                          ; [rbp - IS_SAVED_RBX] = saved eval-loop bytecode IP
    sub rsp, IS_FRAME
    mov qword [rbp - IS_OWNDICT], 0
    mov [rbp - IS_MOD], rdi           ; save module ptr

    ; A module keeps its namespace in mod_dict.  Anything ELSE keeps it in
    ; __dict__, and `from x import *` is allowed over anything else: sys.modules
    ; is an ordinary dict a program may put an ordinary object in, and
    ; importlib's own import_fresh_module does exactly that.  This read
    ; mod_dict off whatever it was handed, so a class registered there gave up
    ; the field that happens to sit at that offset -- a string's characters,
    ; read as a dict pointer, in the crash that found this.
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel module_type]
    cmp rax, rcx
    je .is_real_module
    mov rdi, rax
    mov rsi, rcx
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jnz .is_real_module

    CSTRING rdi, "__dict__"
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - IS_MOD]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    push rax                        ; and a pad: the frame here is odd, so a
                                    ; lone push would misalign the call
    mov rdi, rbx
    call obj_decref
    pop rax
    pop rax
    test rax, rax
    jz .is_no_dict
    V_TEST_PTR rax, rcx
    ja .is_no_dict
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel dict_type]
    cmp rcx, rdx
    je .is_dict_ok
    ; A CLASS answers __dict__ with a mappingproxy, and CPython iterates that
    ; through the mapping protocol.  The dict inside it is the class's own and
    ; the class is alive on the value stack, so unwrapping is safe for exactly
    ; as long as this needs it.
    extern mappingproxy_type
    lea rdx, [rel mappingproxy_type]
    cmp rcx, rdx
    jne .is_no_dict
    push rax
    mov rax, [rax + PyMappingProxyObject.mp_mapping]
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel dict_type]
    cmp rcx, rdx
    pop rcx
    jne .is_no_dict
    ; The PROXY is what is held, not the dict inside it: a class's own dict
    ; would outlive the proxy, but an object that answers __dict__ with a
    ; freshly built mappingproxy owns neither, and the dict goes with it.
    mov [rbp - IS_MODDICT], rax
    mov [rbp - IS_OWNDICT], rcx
    jmp .is_have_dict
.is_dict_ok:
    ; obj_getattr_opt hands back an OWNED reference and this keeps it.  The
    ; object being alive is not enough: `__dict__` is whatever its type
    ; answers with, and a property that builds a dict on each read gives back
    ; the only reference in existence -- releasing it here freed the dict the
    ; walk below was about to read.
    mov [rbp - IS_MODDICT], rax
    mov [rbp - IS_OWNDICT], rax
    jmp .is_have_dict

.is_no_dict:
    RAISE exc_ImportError_type, "from-import-* object has no __dict__ and no __all__"

.is_real_module:
    ; Get mod_dict (+24)
    mov rdi, [rbp - IS_MOD]
    mov rax, [rdi + PyModuleObject.mod_dict]
    test rax, rax
    jz .is_done
    mov [rbp - IS_MODDICT], rax
.is_have_dict:

    ; Get frame locals
    mov rax, [r12 + PyFrame.locals]
    test rax, rax
    jz .is_done
    mov [rbp - IS_LOCALS], rax

    ; Look up "__all__" in mod_dict
    CSTRING rdi, "__all__"
    call str_from_cstr_heap           ; rax = heap str (owned, refcnt=1)
    mov rbx, rax                      ; save key in callee-saved rbx
    mov rdi, [rbp - IS_MODDICT]
    mov rsi, rax                      ; key = "__all__"
    call dict_get                     ; -> rax = owned Value or 0
    ERR_DICT_GET_JUMP
    ; Save result before DECREF of key
    push rax
    push rax                          ; twice: keep rsp 16-byte aligned
    mov rdi, rbx                      ; DECREF "__all__" key string
    call obj_decref
    pop rax
    pop rax                           ; value Value

    test rax, rax
    jz .is_no_all

    ;; --- __all__ found ---
    ; It was assumed to be a list or a tuple.  A set has no ob_item, so
    ; `__all__ = {"a"}` read a tuple's field off a set header and segfaulted.
    ; CPython indexes __all__ with PySequence_GetItem, which is the sq_item
    ; slot -- so a str works (a sequence of one-character names, and it really
    ; does bind them) and a set, a dict or an int is
    ; "'X' object does not support indexing".
    mov rbx, rax                      ; rbx = __all__ Value
    mov qword [rbp - IS_SQITEM], 0
    V_TEST_PTR rbx, rdx
    ja .is_all_not_seq

    mov rax, [rbx + PyObject.ob_type]
    lea rdx, [rel list_type]
    cmp rax, rdx
    je .is_all_list
    lea rdx, [rel tuple_type]
    cmp rax, rdx
    je .is_all_tuple

    ; Neither: go through the sequence protocol, as CPython does.
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .is_all_not_seq_ptr
    mov rdx, [rax + PySequenceMethods.sq_item]
    test rdx, rdx
    jz .is_all_not_seq_ptr
    mov [rbp - IS_SQITEM], rdx
    mov rax, [rax + PySequenceMethods.sq_length]
    test rax, rax
    jz .is_all_not_seq_ptr
    mov rdi, rbx
    call rax
    ERR_M1_JUMP
    mov [rbp - IS_LIMIT], rax
    mov qword [rbp - IS_IDX], 0
    jmp .is_all_loop

.is_all_list:
    mov rcx, [rbx + PyVarObject.ob_size]
    mov [rbp - IS_LIMIT], rcx
    mov rax, [rbx + PyListObject.ob_item]
    jmp .is_all_have_items
.is_all_tuple:
    mov rcx, [rbx + PyVarObject.ob_size]
    mov [rbp - IS_LIMIT], rcx
    mov rax, [rbx + PyTupleObject.ob_item]
.is_all_have_items:
    mov [rbp - IS_ITEMS], rax         ; save payloads ptr
    mov [rbp - IS_ITEM_TAGS], rdx     ; save tags ptr
    mov qword [rbp - IS_IDX], 0

.is_all_loop:
    mov rcx, [rbp - IS_IDX]
    cmp rcx, [rbp - IS_LIMIT]
    jge .is_all_done_drop

    call .is_all_name                 ; rsi = the name at IS_IDX
    mov [rbp - IS_SUBNAME], rsi

    ; Validate __all__ entry is a str (or str subclass)
    V_TEST_PTR rsi, rax
    ja .is_all_bad_name
    mov rax, [rsi + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rax, rdx
    je .is_all_name_ok
    mov rdi, rax
    mov rsi, rdx
    call type_is_subtype
    mov rsi, [rbp - IS_SUBNAME]
    test eax, eax
    jz .is_all_bad_name
.is_all_name_ok:

    ; Look up name in mod_dict
    mov rdi, [rbp - IS_MODDICT]
    call dict_get                     ; -> rax = owned Value or 0
    ERR_DICT_GET_JUMP
    test rax, rax
    jz .is_all_absent                 ; the module does not define it

    ; dict_set(locals, key=name, value)
    mov rdi, [rbp - IS_LOCALS]
    mov rsi, [rbp - IS_SUBNAME]
    mov rdx, rax
    push rdx
    sub rsp, 8
    call dict_set                   ; err: tested below after releasing dict_get ref
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    DECREF_V_VM rdi, rcx
    add rsp, 8
    pop rax
    ERR_M1_JUMP

.is_all_next:
    inc qword [rbp - IS_IDX]
    jmp .is_all_loop

.is_all_bad_name:
    ; Non-str item in __all__: flags = free_all_rbx (bit 1) | (IS_SQITEM != 0 -> bit 2)
    mov r10d, 2
    cmp qword [rbp - IS_SQITEM], 0
    je .is_raise_non_str
    or r10d, 4
    jmp .is_raise_non_str

    ;; .is_all_name -> rsi = the __all__ entry at IS_IDX, borrowed.
    ;; Two shapes: a list or tuple is read straight out of ob_item, and
    ;; anything else goes through the sq_item this type supplied.
.is_all_name:
    sub rsp, 8
    mov rax, [rbp - IS_SQITEM]
    test rax, rax
    jnz .ian_slot
    mov rcx, [rbp - IS_IDX]
    mov rax, [rbp - IS_ITEMS]
    mov rsi, [rax + rcx * 8]
    add rsp, 8
    ret
.ian_slot:
    mov rdi, rbx                      ; the __all__ object
    mov rsi, [rbp - IS_IDX]
    call rax
    ERR_NULL_JUMP
    mov rsi, rax                      ; an owned one-character str; the locals
                                      ; dict takes its own reference, and the
                                      ; leak is bounded by len(__all__)
    add rsp, 8
    ret

.is_all_absent:
    ; Not in the module's dict: first try getattr (PEP 562 module __getattr__
    ; or type descriptors), then fall back to importing a submodule.
    call .is_all_name
    mov [rbp - IS_SUBNAME], rsi
    mov rdi, [rbp - IS_MOD]
    call obj_getattr_opt        ; err: 0 checked below (AttributeError vs pending error)
    test rax, rax
    jz .is_all_try_submod
    mov rdx, rax
    mov rdi, [rbp - IS_LOCALS]
    mov rsi, [rbp - IS_SUBNAME]
    push rdx
    sub rsp, 8
    call dict_set               ; err: tested below after releasing getattr ref
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    DECREF_V_VM rdi, rcx
    add rsp, 8
    pop rax
    ERR_M1_JUMP
    jmp .is_all_next
.is_all_try_submod:
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .is_all_propagate
    mov rdi, [rbp - IS_MOD]
    mov rsi, [rbp - IS_SUBNAME]
    extern import_submodule_attr
    call import_submodule_attr  ; err: 0 goes to .is_all_really_absent, which hands on a pending exception first
    test rax, rax
    jz .is_all_really_absent
    mov rdx, rax
    mov rdi, [rbp - IS_LOCALS]
    mov rsi, [rbp - IS_SUBNAME]
    call dict_set
    ERR_M1_JUMP
    jmp .is_all_next

.is_all_really_absent:
    ; CPython raises AttributeError here rather than binding what it found and
    ; skipping the rest.  That silence is how lib/copyreg.py came to promise
    ; three functions in __all__ while defining none of them.
    ;
    ; Raising from this hand-rolled frame is safe: eval_exception_unwind
    ; reloads rbx, r12, r13 and rsp from the eval_saved_* globals, and
    ; op_import_from already raises from the same subsystem the same way.
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .is_all_propagate
    call .is_all_name
    mov rdi, [rbp - IS_MOD]
    PUBLISH_SP_VM
    xor edx, edx                      ; a get, not a set
    extern raise_no_attribute
    call raise_no_attribute
    ud2
.is_all_propagate:
    ; The submodule was found and its body raised; that is the real cause.
    mov rdi, rbx
    call obj_decref                 ; drop owned __all__ from dict_get
    IS_DROP_OWNDICT
    PUBLISH_SP_VM
    leave
    jmp eval_exception_unwind

.is_all_done_drop:
    mov rdi, rbx
    call obj_decref                 ; drop owned __all__ from dict_get
    jmp .is_done

.is_all_not_seq_ptr:
.is_all_not_seq:
    ; raise_type_error_with_name takes a Value; rbx is already the owned Value.
    mov rsi, rbx
.is_all_not_seq_raise:
    ; __all__ is already owned from dict_get.
    mov [rbp - IS_SUBNAME], rsi
    IS_DROP_OWNDICT
    mov rsi, [rbp - IS_SUBNAME]
    PUBLISH_SP_VM
    CSTRING rdi, `'\x01' object does not support indexing`
    extern raise_type_error_with_name
    jmp raise_type_error_with_name

    ;; --- No __all__: walk dict entries, skip _-prefixed names ---
.is_no_all:
    mov qword [rbp - IS_IDX], 0

.is_dict_loop:
    mov r10, [rbp - IS_MODDICT]
    OBJ_LOCK r10
    mov rcx, [rbp - IS_IDX]
    cmp rcx, [r10 + PyDictObject.capacity]
    jge .is_dict_unlock_done

    mov rsi, [r10 + PyDictObject.entries]
    imul rcx, DICT_ENTRY_SIZE
    lea rbx, [rsi + rcx]              ; rbx = entry ptr

    mov rsi, [rbx + DictEntry.key]
    test rsi, rsi
    jz .is_dict_unlock_next
    mov rdx, [rbx + DictEntry.value]

    ; Keys in __dict__ must be str (or str subclass); skip names starting with '_'
    V_TEST_PTR rsi, r8
    ja .is_dict_bad_key_imm
    mov r8, [rsi + PyObject.ob_type]
    lea r9, [rel str_type]
    cmp r8, r9
    jne .is_dict_check_str_sub
    cmp byte [rsi + PyStrObject.data], '_'
    je .is_dict_unlock_next

.is_dict_pin:
    ; Pin key (and value if taking from entry) under OBJ_LOCK before unlocking
    mov [rbp - IS_SUBNAME], rsi
    INCREF_V_VM rsi, rax
    cmp qword [rbp - IS_OWNDICT], 0
    jne .is_dict_pin_own
    INCREF_V_VM rdx, rax
    OBJ_UNLOCK r10
    mov rbx, rdx                      ; save owned value in callee-saved rbx
.is_dict_set_pinned:
    mov rdi, [rbp - IS_LOCALS]
    call dict_set                     ; err: checked below after dropping pins
    push rax                          ; preserve dict_set rc across DECREF_V
    sub rsp, 8
    mov rdi, [rbp - IS_SUBNAME]
    DECREF_V_VM rdi, rcx
    DECREF_V_VM rbx, rcx
    add rsp, 8
    pop rax
    ERR_M1_JUMP
    jmp .is_dict_next

.is_dict_pin_own:
    OBJ_UNLOCK r10
.is_dict_pin_own_unlocked:
    mov rdi, [rbp - IS_MOD]
    mov rsi, [rbp - IS_SUBNAME]
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    test rax, rax
    jz .is_dict_no_attr
    mov rbx, rax                      ; owned attr value
    mov rdi, [rbp - IS_LOCALS]
    mov rsi, [rbp - IS_SUBNAME]
    mov rdx, rbx
    call dict_set                     ; err: checked below after dropping pins
    push rax                          ; preserve dict_set rc across DECREF_V
    sub rsp, 8
    mov rdi, [rbp - IS_SUBNAME]
    DECREF_V_VM rdi, rcx
    DECREF_V_VM rbx, rcx
    add rsp, 8
    pop rax
    ERR_M1_JUMP
    jmp .is_dict_next

.is_dict_check_str_sub:
    ; Non-exact str key: pin key (and value if taking from entry) before unlocking
    mov [rbp - IS_SUBNAME], rsi
    INCREF_V_VM rsi, rax
    xor ebx, ebx
    cmp qword [rbp - IS_OWNDICT], 0
    jne .is_dict_sub_unlock
    INCREF_V_VM rdx, rax
    mov rbx, rdx
.is_dict_sub_unlock:
    OBJ_UNLOCK r10
    mov rdi, [rbp - IS_SUBNAME]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel str_type]
    call type_is_subtype
    test eax, eax
    jz .is_dict_bad_key_owned
    mov rsi, [rbp - IS_SUBNAME]
    cmp byte [rsi + PyStrObject.data], '_'
    je .is_dict_sub_skip
    cmp qword [rbp - IS_OWNDICT], 0
    jne .is_dict_pin_own_unlocked
    mov rdx, rbx
    jmp .is_dict_set_pinned
.is_dict_sub_skip:
    mov rdi, [rbp - IS_SUBNAME]
    DECREF_V_VM rdi, rcx
    test rbx, rbx
    jz .is_dict_next
    DECREF_V_VM rbx, rcx
    jmp .is_dict_next

.is_dict_bad_key_owned:
    test rbx, rbx
    jz .is_dict_bad_key_owned_raise
    DECREF_V_VM rbx, rcx
.is_dict_bad_key_owned_raise:
    mov r10d, 5                       ; is_dict (1) | free_subname (4)
    jmp .is_raise_non_str

.is_dict_bad_key_imm:
    mov [rbp - IS_SUBNAME], rsi
    OBJ_UNLOCK r10
    mov r10d, 1                       ; is_dict (1)

.is_raise_non_str:
    ; [rbp - IS_SUBNAME] = offending non-str Value
    ; r10d = flags: bit 0 = is_dict, bit 1 = free_all_rbx, bit 2 = free_subname
    mov [rbp - IS_IDX], r10
    mov [rbp - IS_LIMIT], rbx         ; saved __all__ if bit 1 set

    CSTRING rdi, "__name__"
    call str_from_cstr_heap
    mov rbx, rax                      ; owned "__name__" key
    mov rdi, [rbp - IS_MOD]
    mov rsi, rbx
    call obj_getattr_opt              ; err: 0 checked below
    test rax, rax
    jnz .irns_have_modname
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .irns_drop_key_unwind
    mov rdi, [rbp - IS_MOD]
    mov rsi, rbx
    xor edx, edx
    extern set_attribute_error
    call set_attribute_error
.irns_drop_key_unwind:
    mov rdi, rbx
    call obj_decref
    jmp .irns_cleanup_unwind

.irns_have_modname:
    mov [rbp - IS_ITEMS], rax         ; owned modname Value
    mov rdi, rbx
    call obj_decref

    mov rax, [rbp - IS_ITEMS]
    V_TEST_PTR rax, rcx
    ja .irns_bad_modname
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel str_type]
    cmp rdi, rsi
    je .irns_modname_ok
    call type_is_subtype
    test eax, eax
    jz .irns_bad_modname

.irns_modname_ok:
    CSTRING rdx, "Item"
    CSTRING r8, "__all__"
    test qword [rbp - IS_IDX], 1
    jz .irns_fmt_item
    CSTRING rdx, "Key"
    CSTRING r8, "__dict__"
.irns_fmt_item:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s in %S.%s must be str, not %T"
    mov rcx, [rbp - IS_ITEMS]
    mov r9, [rbp - IS_SUBNAME]
    extern exc_format
    call exc_format
    jmp .irns_drop_modname

.irns_bad_modname:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "module __name__ must be a string, not %T"
    mov rdx, [rbp - IS_ITEMS]
    call exc_format

.irns_drop_modname:
    mov rdi, [rbp - IS_ITEMS]
    DECREF_V_VM rdi, rcx

.irns_cleanup_unwind:
    test qword [rbp - IS_IDX], 4
    jz .irns_no_free_sub
    mov rdi, [rbp - IS_SUBNAME]
    DECREF_V_VM rdi, rcx
.irns_no_free_sub:
    test qword [rbp - IS_IDX], 2
    jz .irns_no_free_all
    mov rdi, [rbp - IS_LIMIT]
    DECREF_V_VM rdi, rcx
.irns_no_free_all:
    IS_DROP_OWNDICT
    mov rdi, [rbp - IS_MOD]
    call obj_decref
    PUBLISH_SP_VM
    leave
    jmp eval_exception_unwind

.is_dict_unlock_next:
    OBJ_UNLOCK r10
.is_dict_next:
    inc qword [rbp - IS_IDX]
    jmp .is_dict_loop

.is_dict_unlock_done:
    OBJ_UNLOCK r10
    jmp .is_done

.is_dict_no_attr:
    ; IS_SUBNAME is already owned (pinned above); drop owndict and raise.
    IS_DROP_OWNDICT
    PUBLISH_SP_VM
    mov rdi, [rbp - IS_MOD]
    mov rsi, [rbp - IS_SUBNAME]
    xor edx, edx                      ; a get, not a set
    jmp raise_no_attribute

.is_done:
    IS_DROP_OWNDICT
    ; DECREF module
    mov rdi, [rbp - IS_MOD]
    call obj_decref

    ; Restore and return
    mov rbx, [rbp - IS_SAVED_RBX]                ; restore eval-loop bytecode IP
    leave                             ; mov rsp, rbp; pop rbp
    VPUSH_NONE
    DISPATCH

.ci1_async_gen_wrap:
    ; INTRINSIC_ASYNC_GEN_WRAP: box the value an async generator is about to
    ; yield, so ags_iternext can tell it from an `await` passing through the
    ; same YIELD_VALUE.  Without the box every awaited value is delivered to
    ; the consumer as though it were an item.
    VPOP rdi
    call async_gen_wrap_value
    VPUSH_PTR rax
    DISPATCH

.ci1_stopiter_error:
    ; INTRINSIC_STOPITERATION_ERROR: convert StopIteration (or StopAsyncIteration
    ; in an async generator) to RuntimeError with __cause__ and __context__ set.
    ; Otherwise re-raise the exception as-is.
    mov rax, [r13 - 8]            ; TOS payload (exception)
    test rax, rax
    jz .ci1_si_bare
    ; Determine frame code flags (CO_COROUTINE / CO_ASYNC_GENERATOR)
    mov r8, [r12 + PyFrame.code]
    mov r8d, [r8 + PyCodeObject.co_flags]
    test r8d, CO_ASYNC_GENERATOR
    jnz .ci1_si_check_agen

    ; Ordinary generator or coroutine: check isinstance(exc, StopIteration)
    push r8
    push rax
    mov rdi, rax
    lea rsi, [rel exc_StopIteration_type]
    extern exc_isinstance
    call exc_isinstance           ; err: static exc type cannot fail
    mov ecx, eax
    pop rax
    pop r8
    test ecx, ecx
    jz .ci1_si_reraise
    test r8d, CO_COROUTINE
    jnz .ci1_si_msg_coro
    CSTRING r9, "generator raised StopIteration"
    jmp .ci1_si_wrap
.ci1_si_msg_coro:
    CSTRING r9, "coroutine raised StopIteration"
    jmp .ci1_si_wrap

.ci1_si_check_agen:
    push rax
    sub rsp, 8
    mov rdi, rax
    extern exc_StopAsyncIteration_type
    lea rsi, [rel exc_StopAsyncIteration_type]
    call exc_isinstance           ; err: static exc type cannot fail
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jnz .ci1_si_msg_agen_sai
    push rax
    sub rsp, 8
    mov rdi, rax
    lea rsi, [rel exc_StopIteration_type]
    call exc_isinstance           ; err: static exc type cannot fail
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jz .ci1_si_reraise
    CSTRING r9, "async generator raised StopIteration"
    jmp .ci1_si_wrap
.ci1_si_msg_agen_sai:
    CSTRING r9, "async generator raised StopAsyncIteration"

.ci1_si_wrap:
    ; Pop orig exc from TOS (owned) and wrap in RuntimeError(r9) with __cause__
    VPOP rdi                      ; orig exc (owned)
    PUBLISH_SP_VM
    push rdi                      ; save orig exc
    push r9                       ; save msg cstr (16-aligned: 2 pushes)
    mov rdi, r9
    extern str_from_cstr
    call str_from_cstr
    pop r9
    push rax                      ; save msg str (owned)
    lea rdi, [rel exc_RuntimeError_type]
    mov rsi, rax
    extern exc_new
    call exc_new                  ; rax = new RuntimeError (owned)
    pop rdi                       ; msg str
    push rax                      ; save RuntimeError (16-aligned with orig exc)
    call obj_decref               ; release msg str
    pop rax                       ; RuntimeError
    pop r8                        ; orig exc (owned)
    ; __cause__ = orig (takes ownership of r8 ref), __suppress_context__ = 1,
    ; and __context__ = orig (exc_set_context INCREFs)
    mov [rax + PyExceptionObject.exc_cause], r8
    mov qword [rax + PyExceptionObject.exc_suppress], 1
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rsi, r8
    extern exc_set_context
    call exc_set_context
    add rsp, 8
    pop rdi                       ; RuntimeError (owned)
    extern raise_exception_obj
    jmp raise_exception_obj

.ci1_si_bare:
    VPOP rdi
    PUBLISH_SP_VM
    RAISE exc_RuntimeError_type, "generator raised StopIteration"
.ci1_si_reraise:
    ; Not StopIteration — leave the exception on TOS and dispatch to the
    ; following RERAISE 1 so it restores lasti (disp_ip) before unwinding
    ; (matching CPython Python/intrinsics.c:stopiteration_error).
    DISPATCH

.ci1_unary_positive:
    ; +x invokes the type's nb_positive slot (for user classes defining __pos__
    ; and custom numeric types); int and float immediates return unchanged.
    mov rax, [r13 - 8]
    V_TEST_PTR rax, rcx
    ja .ci1_pos_done            ; an int or float immediate: +x is x
    mov rcx, [rax + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_number]
    test rcx, rcx
    jz .ci1_pos_error
    mov rcx, [rcx + PyNumberMethods.nb_positive]
    test rcx, rcx
    jz .ci1_pos_error
    push rax
    push rax                    ; twice: keep rsp 16-byte aligned
    mov rdi, rax                ; a pointer is its own Value
    call rcx                    ; nb_positive returns a Value, or NULL
    ERR_PENDING_JUMP
    test rax, rax
    jz .ci1_pos_declined        ; a slot may decline; storing the NULL put a
    mov [r13 - 8], rax          ; raw 0 on the value stack for later to find
    pop rdi
    pop rdi                     ; rdi = the operand, still owned
    DECREF_V_VM rdi, rcx

.ci1_pos_done:
    DISPATCH

.ci1_pos_declined:
    pop rdi
    pop rdi
.ci1_pos_error:
    RAISE exc_TypeError_type, "bad operand type for unary +"

.ci1_list_to_tuple:
    ; Convert list to tuple
    VPOP rdi                   ; rdi = list Value
    V_TEST_PTR rdi, rsi
    ja .ci1_l2t_error
    push rdi                   ; save for DECREF

    ; Get list size and items
    mov rcx, [rdi + PyListObject.ob_size]
    mov rsi, [rdi + PyListObject.ob_item]
    push rcx
    push rsi
    push rdx

    ; Create tuple of same size
    mov rdi, rcx
    call tuple_new
    ; (tuple in rax — use stack, do NOT clobber rbx which is the bytecode IP)
    pop r11                    ; tags ptr
    pop rsi                    ; payloads ptr
    pop rcx                    ; count
    push rax                   ; save tuple

    ; Copy items from list to tuple, INCREF each
    xor edx, edx
.ci1_l2t_loop:
    cmp rdx, rcx
    jge .ci1_l2t_done
    push rcx
    push rdx
    push rsi

    mov rdi, [rsi + rdx * 8]        ; item Value
    mov rax, [rsp + 24]             ; tuple from stack
    mov r8, [rax + PyTupleObject.ob_item]
    mov [r8 + rdx * 8], rdi
    INCREF_V_VM rdi, r9

    pop rsi
    pop rdx
    pop rcx
    inc rdx
    jmp .ci1_l2t_loop

.ci1_l2t_done:
    pop rax                    ; tuple
    VPUSH_PTR rax

    ; DECREF list
    pop rdi
    DECREF_REG_VM rdi

    DISPATCH

.ci1_l2t_error:
    RAISE exc_TypeError_type, "list expected"
END_FUNC op_call_intrinsic_1

;; ============================================================================
;; intrinsic_display(rdi = Value) -> rax = 0 ok, 1 with an exception pending
;;
;; INTRINSIC_PRINT's body, out of line because the handler carves no frame.
;; Calls sys.displayhook(value) -- the attribute, so that a program which
;; replaced it is the one that decides what an interactive statement echoes.
;; With no sys module there is nothing to display and nothing to report.
;; ============================================================================
ID_VAL    equ 8
ID_NAME   equ 16
ID_HOOK   equ 24
ID_FRAME  equ 32            ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL intrinsic_display, ID_FRAME
    mov [rbp - ID_VAL], rdi
    extern sys_module_obj
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .id_ok
    mov [rbp - ID_HOOK], rax

    CSTRING rdi, "displayhook"
    call str_from_cstr_heap
    mov [rbp - ID_NAME], rax
    mov rdi, [rbp - ID_HOOK]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - ID_HOOK], rax
    mov rdi, [rbp - ID_NAME]
    call obj_decref
    mov rax, [rbp - ID_HOOK]
    test rax, rax
    jnz .id_call_hook
    cmp qword [gs:ThreadState.current_exception], 0
    jne .id_raised
    SET_EXC exc_RuntimeError_type, "lost sys.displayhook"
    jmp .id_raised
.id_call_hook:

    sub rsp, 16
    mov rax, [rbp - ID_VAL]
    mov [rsp], rax
    mov rdi, [rbp - ID_HOOK]
    mov rsi, rsp
    mov edx, 1
    extern obj_call_n
    call obj_call_n             ; err: .id_raised, below
    add rsp, 16
    mov [rbp - ID_VAL], rax     ; the hook's result, or 0
    ; A Value: sys.displayhook is whatever a program put there, and obj_decref
    ; would write through an immediate.
    mov rdi, [rbp - ID_HOOK]
    DECREF_V rdi, rcx
    mov rax, [rbp - ID_VAL]
    test rax, rax
    jz .id_raised
    DECREF_V rax, rcx
.id_ok:
    xor eax, eax
    leave
    ret
.id_raised:
    mov eax, 1
    leave
    ret
END_FUNC intrinsic_display

;; ============================================================================
;; op_get_len(stack: obj -> obj, len) -> DISPATCH
;; Push len(TOS) without popping TOS.
;;
;; Opcode 30: GET_LEN
;; Used by match statements: push len, keep original on stack.
;; ============================================================================

DEF_FUNC_BARE op_get_len
    PUBLISH_FRAME
    ; PEEK TOS (don't pop)
    mov rdi, [r13 - 8]
    V_TEST_PTR rdi, rax
    ja .gl_error_nopop          ; an immediate has no len()
    push rdi                    ; save obj

    ; Get length
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .gl_try_mapping
    mov rax, [rax + PySequenceMethods.sq_length]
    test rax, rax
    jz .gl_try_mapping
    ; One saved word is an odd number of slots, and rsp is 16-byte aligned on
    ; entry to a handler.  The pad is local to the call because .gl_error_nopop
    ; is reached before the push and must not unwind it.
    sub rsp, 8
    call rax
    ERR_M1_JUMP
    add rsp, 8
    jmp .gl_got_len

.gl_try_mapping:
    pop rdi
    push rdi
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .gl_error
    mov rax, [rax + PyMappingMethods.mp_length]
    test rax, rax
    jz .gl_error
    sub rsp, 8                  ; the same pad, for the same reason
    call rax
    ERR_M1_JUMP
    add rsp, 8

.gl_got_len:
    pop rdi                     ; discard saved obj
    ; Convert length (in rax) to SmallInt and push
    VPUSH_INT rax, rdx
    DISPATCH

.gl_error:
    pop rdi
.gl_error_nopop:
    RAISE exc_TypeError_type, "object has no len()"
END_FUNC op_get_len

;; ============================================================================
;; op_setup_annotations() -> DISPATCH
;; Create __annotations__ dict in locals.
;;
;; Opcode 85: SETUP_ANNOTATIONS
;; ============================================================================
extern dict_new

; A handler is entered 16-byte ALIGNED, so `push rbp` plus two saves leaves rsp
; 8 out at every call below.  The third push is the slot that puts it back --
; and it has to be a push rather than a DEF_FUNC frame, because this handler's
; epilogue is a hand-written `pop rbp` with no `leave`, so a frame would never
; be discarded and the eval loop's stack would sink 8 bytes per execution.
DEF_FUNC op_setup_annotations
    PUBLISH_FRAME
    push rbx
    push r12                    ; save eval loop r12
    push r13                    ; unused; the alignment slot

    ; Check if locals dict exists
    mov rbx, [r12 + PyFrame.locals]
    test rbx, rbx
    jz .sa_done

    ; The key first: both arms below need it.
    CSTRING rdi, "__annotations__"
    call str_from_cstr_heap
    mov r13, rax                ; the key, owned

    ; A frame's locals need not be a dict -- exec() takes any mapping, and
    ; CPython's SETUP_ANNOTATIONS has an arm for each.  This one handed
    ; whatever it found to dict_set, which probed the object's header as a
    ; hash table; CPython's test_grammar.test_var_annot_refleak passes a
    ; class with __getitem__ and __setitem__ and died there.
    extern dict_type
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .sa_dict
    REQUIRE_DICT_TYPE rax, rcx, .sa_mapping

.sa_dict:
    ; Only when it is not already there.  Installing a fresh one unconditionally
    ; discarded whatever an enclosing class body had put in it -- CPython looks
    ; first too.
    mov rdi, rbx
    mov rsi, r13
    call dict_get
    ERR_DICT_GET_JUMP
    test rax, rax
    jz .sa_make_ann
    DECREF_V_VM rax, rcx
    jmp .sa_have
.sa_make_ann:

    call dict_new
    mov r12, rax                ; the new annotations dict
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r12
    call dict_set
    ERR_M1_JUMP
    mov rdi, r12
    call obj_decref             ; dict_set took its own reference
    jmp .sa_have

.sa_mapping:
    ; Through mapping_getitem_opt rather than mp_subscript: a heaptype's slot
    ; does not RETURN when __getitem__ raises, so the miss this arm exists to
    ; absorb would escape as a KeyError from an opcode that has nothing to do
    ; with it.
    mov rdi, rbx
    mov rsi, r13
    extern mapping_getitem_opt
    call mapping_getitem_opt    ; err: 0, absent or raised, goes to .sa_map_missing
    test rax, rax
    jz .sa_map_missing
    mov rdi, rax
    DECREF_V_VM rdi, rsi           ; it exists; only its presence mattered
    jmp .sa_have

.sa_map_missing:
    ; A miss RAISES here where a dict answers NULL.  CPython clears a KeyError
    ; and lets anything else through; clearing whatever it was keeps an
    ; exception from a mapping's __getitem__ out of an opcode that has nothing
    ; to do with it.
    ;
    ; Only a KeyError, now that a builtin __getitem__ returns its refusal: the
    ; TypeError a str or a list answers a name with is not a miss.
    mov rdi, [r15 + ThreadState.current_exception]
    test rdi, rdi
    jz .sa_map_make
    extern exc_KeyError_type
    lea rsi, [rel exc_KeyError_type]
    call exc_isinstance     ; err: a static type is never refused
    test eax, eax
    jz .sa_map_raised
    mov rdi, [r15 + ThreadState.current_exception]
    mov qword [r15 + ThreadState.current_exception], 0
    call obj_decref
.sa_map_make:
    call dict_new
    mov r12, rax
    mov rax, [rbx + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .sa_map_free
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r12
    call rax
    movsxd rax, eax
    ERR_M1_JUMP
.sa_map_free:
    mov rdi, r12
    call obj_decref

.sa_have:
    mov rdi, r13
    call obj_decref             ; the key

.sa_done:
    pop r13
    pop r12
    pop rbx
    pop rbp
    DISPATCH

.sa_map_raised:
    ; Not a miss: the key is still ours, and the unwinder resets everything
    ; this handler pushed.
    mov rdi, r13
    call obj_decref
    jmp eval_exception_unwind
END_FUNC op_setup_annotations

;; ============================================================================
;; op_load_locals(stack: -> locals) -> DISPATCH
;; Push locals dict.
;;
;; Opcode 87: LOAD_LOCALS
;; ============================================================================
DEF_FUNC_BARE op_load_locals
    PUBLISH_FRAME
    mov rax, [r12 + PyFrame.locals]
    test rax, rax
    jz .ll_error
    INCREF_VM rax
    VPUSH_PTR rax
    DISPATCH
.ll_error:
    RAISE exc_RuntimeError_type, "no locals dict"
END_FUNC op_load_locals

;; ============================================================================
;; op_load_from_dict_or_globals(ecx = name_idx, stack: dict -> val) -> DISPATCH
;; Load from dict on TOS, fallback to globals then builtins.
;;
;; Opcode 175: LOAD_FROM_DICT_OR_GLOBALS
;; Used in class body comprehensions.
;; ============================================================================

;; ============================================================================
;; lfd_lookup_mapping(rdi = mapping ptr, rsi = name str) -> rax = owned Value or 0
;; Look up `name` in a class namespace mapping (exact dict via dict_get, or
;; custom/subclass mapping via tp_as_mapping->mp_subscript).  KeyError is
;; cleared and returns 0 (absent); any other exception remains pending.
;; Fails: 0?
;; ============================================================================
DEF_FUNC_LOCAL lfd_lookup_mapping
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    jne .llm_generic
    call dict_get               ; err: 0 with rdx==-2 leaves exception pending
    leave
    ret
.llm_generic:
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .llm_not_mapping
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .llm_not_mapping
    call rax                    ; err: 0 checked below; KeyError means absent
    test rax, rax
    jnz .llm_done
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .llm_miss
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_KeyError_type]
    call type_is_subtype
    test eax, eax
    jz .llm_miss                ; non-KeyError stays pending
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.llm_miss:
    xor eax, eax
.llm_done:
    leave
    ret
.llm_not_mapping:
    extern set_exception
    SET_EXC exc_TypeError_type, "dict expected"
    xor eax, eax
    leave
    ret
END_FUNC lfd_lookup_mapping

;; ============================================================================
;; op_load_from_dict_or_globals(ecx = name_idx, stack: dict -> val) -> DISPATCH
;; ============================================================================
DEF_FUNC_BARE op_load_from_dict_or_globals
    PUBLISH_FRAME
    ; ecx = name index (payload array: 8-byte stride)
    shl ecx, 3
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rcx]       ; name string
    push rsi

    ; Pop dict from TOS
    VPOP rdi
    push rdi                    ; save dict
    V_TEST_PTR rdi, r8
    ja .lfdg_not_dict

    ; Try dict/mapping first
    mov rsi, [rsp + 8]         ; name
    call lfd_lookup_mapping
    ERR_PENDING_JUMP
    test rax, rax               ; 0 is a miss
    jnz .lfdg_found

    ; Try globals (honoring dict subclasses such as __missing__)
    mov rdi, [r12 + PyFrame.globals]
    mov rsi, [rsp + 8]         ; name
    call lfd_lookup_mapping
    ERR_PENDING_JUMP
    test rax, rax               ; 0 is a miss
    jnz .lfdg_found

    ; DECREF dict (owned ref from TOS) before builtins lookup.  Read, not
    ; popped: with the name under it the slot keeps the DECREF's dealloc call
    ; aligned.
    mov rdi, [rsp]              ; saved dict
    DECREF_VM rdi
    add rsp, 8                  ; the dict's slot
    ; The dict's slot is gone now, and the stack published on entry still
    ; counts it: a raise from here on -- the builtins lookup, or the
    ; NameError below -- would have the unwinder release the dict a second
    ; time.  Every metaclass namespace came out of such a miss one
    ; reference short.
    PUBLISH_SP_VM
    pop rsi                     ; name
    push rsi
    push rsi                    ; keep name across builtins lookup (16-aligned)

    ; Try builtins
    mov rdi, [r12 + PyFrame.builtins]
    call lfd_lookup_mapping
    ERR_PENDING_JUMP
    pop rdi                     ; name
    pop rsi
    test rax, rax               ; 0 is a miss
    jnz .lfdg_found_no_pop

    ; Not found: raise NameError with .name set
    extern raise_name_not_defined
    call raise_name_not_defined

.lfdg_found:
    ; dict_get already returns an owned Value.
    ; Save the result across the DECREF
    push rax
    push rax                    ; twice: rsp keeps its alignment
    mov rdi, [rsp + 16]        ; saved dict (shifted by 2 pushes)
    DECREF_VM rdi
    pop rax
    pop rax
    add rsp, 16                 ; pop saved dict + name
    VPUSH rax
    DISPATCH

.lfdg_not_dict:
    ; Not a dict on TOS
    pop rdi
    pop rsi
    RAISE exc_TypeError_type, "dict expected"

.lfdg_found_no_pop:
    ; dict already DECREFed in builtins path; already owned from dict_get
    VPUSH rax
    DISPATCH
END_FUNC op_load_from_dict_or_globals

;; ============================================================================
;; op_load_from_dict_or_deref(ecx = slot, stack: dict -> val) -> DISPATCH
;; Load from dict on TOS, fallback to cell deref.
;;
;; Opcode 176: LOAD_FROM_DICT_OR_DEREF
;; Used in class bodies that access closure variables directly (e.g. val = x).
;; Pop dict from TOS. Try dict[name] first. If not found, fall back to
;; loading through cell at localsplus[arg] (same as LOAD_DEREF).
;; ============================================================================
global op_load_from_dict_or_deref

LFDOD_DICT  equ 8
LFDOD_ARG   equ 16
LFDOD_FRAME equ 24          ; + 0 pushes = 16

DEF_FUNC op_load_from_dict_or_deref, LFDOD_FRAME
    PUBLISH_FRAME
    mov [rbp - LFDOD_ARG], ecx    ; save arg (localsplus index)

    ; Resolve the name from co_localsplusnames[arg] (the tuple indexed by the
    ; localsplus oparg, not co_names).
    mov rax, [r12 + PyFrame.code]
    mov rax, [rax + PyCodeObject.co_localsplusnames]
    test rax, rax
    jz .lfdod_name_fallback
    movsxd rcx, ecx
    cmp rcx, [rax + PyTupleObject.ob_size]
    jae .lfdod_name_fallback
    mov rax, [rax + PyTupleObject.ob_item]
    mov rsi, [rax + rcx*8]
    jmp .lfdod_have_name
.lfdod_name_fallback:
    mov ecx, [rbp - LFDOD_ARG]
    shl ecx, 3
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rcx]          ; name string
.lfdod_have_name:

    ; Pop dict from TOS
    VPOP rdi
    mov [rbp - LFDOD_DICT], rdi   ; save dict
    V_TEST_PTR rdi, r8
    ja .lfdod_error

    ; Try dict/mapping first (the name is a string, so it is already a Value)
    call lfd_lookup_mapping
    ERR_PENDING_JUMP
    test rax, rax
    jnz .lfdod_found_owned

    ; Not in dict — fall back to cell deref (like LOAD_DEREF)
    mov ecx, [rbp - LFDOD_ARG]
    mov rax, [r12 + PyFrame.localsplus + rcx*8]  ; cell object
    test rax, rax
    jz .lfdod_error
    mov rax, [rax + PyCellObject.ob_ref]
    test rax, rax                 ; 0 means an empty cell
    jz .lfdod_error

.lfdod_found:
    ; INCREF result (borrowed ref from cell) before DECREF dict
    INCREF_V_VM rax, rdx
.lfdod_found_owned:
    ; Save result across DECREF of owned dict ref
    push rax
    push rax
    mov rdi, [rbp - LFDOD_DICT]
    DECREF_VM rdi
    pop rax
    pop rax
    VPUSH rax
    leave
    DISPATCH

.lfdod_error:
    mov rdi, [rbp - LFDOD_DICT]
    XDECREF_V_VM rdi, rcx
    PUBLISH_SP_VM
    mov edi, [rbp - LFDOD_ARG]
    leave
    extern unbound_local_raise
    jmp unbound_local_raise
END_FUNC op_load_from_dict_or_deref

;; ============================================================================
;; op_match_mapping(stack: subj -> subj, bool) -> DISPATCH
;; Check if TOS is a mapping type.
;;
;; Opcode 31: MATCH_MAPPING
;; Push True if TOS is dict/mapping, False otherwise. Don't pop TOS.
;; ============================================================================

DEF_FUNC_BARE op_match_mapping
    mov rdi, [r13 - 8]            ; peek TOS
    V_TEST_PTR rdi, rax
    ja .mm_false                   ; an immediate is not a mapping
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, TYPE_FLAG_MAPPING
    test [rax + PyTypeObject.tp_flags], rcx
    jz .mm_false
.mm_true:
    lea rax, [rel bool_true]
    INCREF_VM rax
    VPUSH_PTR rax
    DISPATCH
.mm_false:
    lea rax, [rel bool_false]
    INCREF_VM rax
    VPUSH_PTR rax
    DISPATCH
END_FUNC op_match_mapping

;; ============================================================================
;; op_match_sequence(stack: subj -> subj, bool) -> DISPATCH
;; Check if TOS is a sequence type.
;;
;; Opcode 32: MATCH_SEQUENCE
;; Push True if TOS has TYPE_FLAG_SEQUENCE, False otherwise. Don't pop TOS.
;; ============================================================================
DEF_FUNC_BARE op_match_sequence
    mov rdi, [r13 - 8]            ; peek TOS
    V_TEST_PTR rdi, rax
    ja .ms_false                   ; an immediate is not a sequence
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, TYPE_FLAG_SEQUENCE
    test [rax + PyTypeObject.tp_flags], rcx
    jz .ms_false
.ms_true:
    lea rax, [rel bool_true]
    INCREF_VM rax
    VPUSH_PTR rax
    DISPATCH
.ms_false:
    lea rax, [rel bool_false]
    INCREF_VM rax
    VPUSH_PTR rax
    DISPATCH
END_FUNC op_match_sequence

;; ============================================================================
;; op_match_keys(stack: subj, keys -> subj, keys, vals|None) -> DISPATCH
;; Match mapping keys.
;;
;; Opcode 33: MATCH_KEYS
;; TOS = keys tuple, TOS1 = subject (mapping)
;; If all keys in tuple exist in subject, push tuple of values
;; Otherwise push None
;; ============================================================================
DEF_FUNC op_match_keys, MK_FRAME
    PUBLISH_FRAME

    ; TOS = keys tuple, TOS1 = subject (8-byte Value slots)
    ; Peek at both — don't pop either! Push result on top.
    mov rax, [r13 - 8]            ; keys tuple (TOS)
    mov [rbp - MK_KEYS], rax
    mov rax, [r13 - 16]           ; subject (TOS1)
    mov [rbp - MK_SUBJ], rax
    mov qword [rbp - MK_GETFN], 0

    ; Allocate values tuple
    mov rax, [rbp - MK_KEYS]
    mov rdi, [rax + PyTupleObject.ob_size]
    mov [rbp - MK_NKEYS], rdi     ; save nkeys
    call tuple_new
    mov [rbp - MK_VALS], rax      ; values tuple

    cmp qword [rbp - MK_NKEYS], 0
    je .mk_success

    ; Reject runtime duplicate mapping keys (e.g. `{Keys.KEY: y, 'a': z}`)
    ; with ValueError, matching CPython's MATCH_KEYS.
    cmp qword [rbp - MK_NKEYS], 2
    jl .mk_no_dup_check
    extern set_new
    extern set_contains
    extern set_add
    call set_new
    mov [rbp - MK_GETFN], rax           ; temporary seen set
    mov qword [rbp - MK_I], 0
.mk_dup_loop:
    mov rdx, [rbp - MK_I]
    cmp rdx, [rbp - MK_NKEYS]
    jge .mk_dup_done
    mov rax, [rbp - MK_KEYS]
    mov rsi, [rax + PyTupleObject.ob_item]
    mov rsi, [rsi + rdx*8]
    mov [rbp - MK_ARGS], rsi
    mov rdi, [rbp - MK_GETFN]
    call set_contains
    ERR_M1 .mk_error
    test eax, eax
    jnz .mk_dup_key_err
    mov rdi, [rbp - MK_GETFN]
    mov rsi, [rbp - MK_ARGS]
    call set_add
    ERR_M1 .mk_error
    inc qword [rbp - MK_I]
    jmp .mk_dup_loop
.mk_dup_key_err:
    extern exc_ValueError_type
    SET_EXC exc_ValueError_type, "mapping pattern checks duplicate key"
    jmp .mk_error
.mk_dup_done:
    mov rdi, [rbp - MK_GETFN]
    call obj_decref
    mov qword [rbp - MK_GETFN], 0

.mk_no_dup_check:
    mov qword [rbp - MK_I], 0

    ; Exact dict cannot override get(), so use dict_get directly.  Dict
    ; subclasses and Mapping ABCs resolve subject.get once and call
    ; get(key, dummy_sentinel) per key, matching CPython's MATCH_KEYS.
    mov rdi, [rbp - MK_SUBJ]
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    jne .mk_generic_setup

.mk_loop:
    mov rdx, [rbp - MK_I]
    cmp rdx, [rbp - MK_NKEYS]
    jge .mk_success

    ; Get key
    mov rax, [rbp - MK_KEYS]
    mov rsi, [rax + PyTupleObject.ob_item]        ; payloads
    mov rsi, [rsi + rdx*8]                         ; key payload

    ; Look up in subject
    mov rdi, [rbp - MK_SUBJ]
    call dict_get
    ERR_DICT_GET .mk_error
    test rax, rax
    jz .mk_fail

    ; Store value in values tuple (already owned from dict_get)
    mov rdx, [rbp - MK_I]
    mov rcx, [rbp - MK_VALS]
    mov r8, [rcx + PyTupleObject.ob_item]
    mov [r8 + rdx * 8], rax

    inc qword [rbp - MK_I]
    jmp .mk_loop

.mk_generic_setup:
    CSTRING rdi, "get"
    call str_from_cstr_heap
    mov [rbp - MK_ARGS], rax
    mov rdi, [rbp - MK_SUBJ]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked below after releasing name
    mov [rbp - MK_GETFN], rax
    mov rdi, [rbp - MK_ARGS]
    call obj_decref
    cmp qword [rbp - MK_GETFN], 0
    jne .mk_generic_loop
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .mk_error
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "mapping has no 'get' method"
    jmp .mk_error

.mk_generic_loop:
    mov rdx, [rbp - MK_I]
    cmp rdx, [rbp - MK_NKEYS]
    jge .mk_generic_ok

    mov rax, [rbp - MK_KEYS]
    mov rsi, [rax + PyTupleObject.ob_item]
    mov rsi, [rsi + rdx*8]
    mov [rbp - MK_ARGS], rsi
    lea rax, [rel mk_dummy_sentinel]
    mov [rbp - MK_ARGS + 8], rax

    mov rdi, [rbp - MK_GETFN]
    lea rsi, [rbp - MK_ARGS]
    mov edx, 2
    call obj_call_n
    ERR_NULL .mk_error

    lea rdx, [rel mk_dummy_sentinel]
    cmp rax, rdx
    je .mk_fail_sentinel

    mov rdx, [rbp - MK_I]
    mov rcx, [rbp - MK_VALS]
    mov r8, [rcx + PyTupleObject.ob_item]
    mov [r8 + rdx * 8], rax

    inc qword [rbp - MK_I]
    jmp .mk_generic_loop

.mk_generic_ok:
    mov rdi, [rbp - MK_GETFN]
    DECREF_V_VM rdi, rcx
    mov qword [rbp - MK_GETFN], 0

.mk_success:
    ; Push values tuple on top (stack: subject, keys, values_tuple)
    mov rax, [rbp - MK_VALS]
    VPUSH_PTR rax
    jmp .mk_done

.mk_fail_sentinel:
    DECREF_V_VM rax, rcx
.mk_fail:
    mov rdi, [rbp - MK_GETFN]
    test rdi, rdi
    jz .mk_fail_vals
    DECREF_V_VM rdi, rcx
.mk_fail_vals:
    ; DECREF partial values tuple
    mov rdi, [rbp - MK_VALS]
    call obj_decref
    ; Push None on top to indicate failure (stack: subject, keys, None)
    LOAD_NONE rax
    INCREF_VM rax
    VPUSH_PTR rax

.mk_done:
    leave
    DISPATCH
.mk_error:
    mov rdi, [rbp - MK_GETFN]
    test rdi, rdi
    jz .mk_err_vals
    DECREF_V_VM rdi, rcx
.mk_err_vals:
    mov rdi, [rbp - MK_VALS]
    call obj_decref
    leave
    jmp eval_exception_unwind
END_FUNC op_match_keys

;; ============================================================================
;; op_match_class(ecx = npos, stack: subj, cls, kw -> attrs|None) -> DISPATCH
;; Structural pattern matching: match class.
;;
;; Opcode 152: MATCH_CLASS
;; Stack before: subject(TOS2), class(TOS1), kw_attrs_tuple(TOS)
;; Arg (ecx) = npos (number of positional sub-patterns)
;; Stack after: attrs_tuple (success) or None (failure)
;; All 3 inputs consumed.
;; ============================================================================

; Stack layout constants (MC_ prefix)
MC_SUBJ      equ 8
MC_CLASS     equ 16
MC_KWATTRS   equ 24
MC_NPOS      equ 32
MC_RESULT    equ 40
MC_MATCHARGS equ 48
MC_IDX       equ 56
MC_SUBJ_TAG  equ 64
MC_ORIGIN    equ 72   ; the subject's type, for the __match_args__ walk
MC_BADTYPE   equ 80   ; the type named in a __match_args__ TypeError
MC_BADVAL    equ 88   ; and the payload it came from, before the release
MC_BADTAG    equ 96   ; with its tag: dict_get answers the legacy pair here
; The three __match_args__ messages carry a class name and sometimes two
; counts, so they are composed rather than literal.  Derived, so growing the
; scalars above cannot walk into the buffer.
; A handler is entered aligned, so the frame has to be 8 mod 16 with no
; pushes -- which is what the 104 this replaced was.
MC_BUFLEN    equ 240
MC_BUF       equ 104 + MC_BUFLEN
MC_FRAME     equ MC_BUF         ; + 0 pushes = 344, which is 8 mod 16


DEF_FUNC op_match_class, MC_FRAME
    PUBLISH_FRAME

    ; Pop all 3 inputs
    VPOP rax                        ; kw_attrs tuple (TOS)
    mov [rbp - MC_KWATTRS], rax
    VPOP rax                        ; class (TOS1)
    mov [rbp - MC_CLASS], rax
    VPOP rax                        ; subject Value (TOS2)
    mov [rbp - MC_SUBJ], rax

    mov [rbp - MC_NPOS], rcx        ; save npos
    mov qword [rbp - MC_RESULT], 0  ; result tuple (NULL initially)
    mov qword [rbp - MC_MATCHARGS], 0  ; __match_args__ (NULL initially)

    ;; --- isinstance check ---
    ;; Get subject's type (immediate-aware)
    mov rax, [rbp - MC_SUBJ]
    V_TEST_PTR rax, rdx
    ja .mc_imm_type
    ; Everything else is a heap pointer (including None, an ordinary heap singleton).
    mov rdx, [rax + PyObject.ob_type]
    jmp .mc_got_type

.mc_imm_type:
    lea rdx, [rel int_type]
    V_IS_INT rax, rcx
    jae .mc_got_type
    lea rdx, [rel float_type]

.mc_got_type:
    ; rdx = subject's type; the test is over its MRO, not its tp_base chain
    mov [rbp - MC_ORIGIN], rdx
    mov rdi, rdx
    mov rsi, [rbp - MC_CLASS]
    call type_is_subtype
    test eax, eax
    jnz .mc_isinstance_ok
    ; Not an instance of class — fail
    jmp .mc_fail

.mc_isinstance_ok:
    ;; --- Get __match_args__ if npos > 0 ---
    mov rcx, [rbp - MC_NPOS]
    test rcx, rcx
    jz .mc_no_matchargs_needed

    ; Look up __match_args__ on the class via tp_dict chain
    mov r8, [rbp - MC_CLASS]       ; start at class
.mc_matchargs_walk:
    mov rdi, [r8 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .mc_matchargs_next_base

    ; Look up "__match_args__" in dict
    push r8
    push rdi                        ; save dict
    lea rdi, [rel .mc_matchargs_cstr]
    call str_from_cstr_heap
    mov rsi, rax                    ; rsi = "__match_args__" str obj
    pop rdi                         ; restore dict
    push rsi                        ; save string for DECREF
    call dict_get_mro
    pop rsi                         ; rsi = string to DECREF
    push rax                        ; save dict_get_mro Value
    mov rdi, rsi
    call obj_decref
    pop rax                         ; restore dict_get_mro Value
    pop r8                          ; restore type pointer

    test rax, rax
    jnz .mc_matchargs_found

.mc_matchargs_next_base:
    MRO_NEXT r8, [rbp - MC_CLASS]
    test r8, r8
    jnz .mc_matchargs_walk

    ; __match_args__ nowhere on the MRO and npos > 0. Builtin self-matching
    ; types (CPY_TPFLAGS_MATCH_SELF = 0x00400000) accept 1 positional pattern
    ; capturing the subject itself.
    mov rdi, [rbp - MC_CLASS]
    extern type_cpython_flags
    call type_cpython_flags
    test eax, 0x00400000
    jz .mc_too_few
    cmp qword [rbp - MC_NPOS], 1
    jg .mc_too_few_self
    ; Allocate result tuple: 1 + len(kw_attrs), place subject at slot 0.
    mov edi, 1
    mov rax, [rbp - MC_KWATTRS]
    add rdi, [rax + PyTupleObject.ob_size]
    call tuple_new
    mov [rbp - MC_RESULT], rax
    mov rcx, [rbp - MC_SUBJ]
    INCREF_V_VM rcx, rdx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx
    jmp .mc_kw_start

.mc_matchargs_found:
    ; rax = whatever the MRO answered with (owned Value from dict_get_mro).
    ; It has to BE an exact tuple: CPython's PyTuple_CheckExact demands it.
    mov [rbp - MC_BADVAL], rax
    V_TEST_PTR rax, rdx
    ja .mc_matchargs_not_tuple
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .mc_matchargs_not_tuple
    mov [rbp - MC_MATCHARGS], rax   ; already owned from dict_get_mro

    ; Verify length >= npos
    mov rcx, [rbp - MC_NPOS]
    mov rdx, [rax + PyTupleObject.ob_size]
    cmp rdx, rcx
    jl .mc_too_few                  ; CPython raises here rather than failing

.mc_no_matchargs_needed:
    ;; --- Allocate result tuple: npos + len(kw_attrs) ---
    mov rdi, [rbp - MC_NPOS]
    mov rax, [rbp - MC_KWATTRS]
    add rdi, [rax + PyTupleObject.ob_size]
    call tuple_new
    mov [rbp - MC_RESULT], rax

    ;; --- Positional loop: i=0..npos-1 ---
    mov qword [rbp - MC_IDX], 0
.mc_pos_loop:
    mov rcx, [rbp - MC_IDX]
    cmp rcx, [rbp - MC_NPOS]
    jge .mc_kw_start

    ; Get attr name from __match_args__[i]
    mov rax, [rbp - MC_MATCHARGS]
    mov rsi, [rax + PyTupleObject.ob_item]       ; payloads
    mov rsi, [rsi + rcx*8]                       ; name string
    ; It has to BE a string: tp_getattr is about to read PyStrObject.data off
    ; it, and an int element is an immediate with no header at all.
    V_TEST_PTR rsi, rdx
    ja .mc_bad_element
    mov rdx, [rsi + PyObject.ob_type]
    lea rax, [rel str_type]
    cmp rdx, rax
    jne .mc_bad_element

    ; Reject duplicate attribute names across __match_args__[0..i-1] and
    ; kw_attrs (e.g. __match_args__ = ('a', 'a') or Class(y, a=z)).
    ; Compare exact length + bytes (NUL-safe) rather than ap_strcmp.
    mov [rbp - MC_BADVAL], rsi          ; save current attr PyStrObject*
    xor r8d, r8d
.mc_dup_pos:
    cmp r8, [rbp - MC_IDX]
    jge .mc_dup_kw_init
    mov rax, [rbp - MC_MATCHARGS]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdi, [rdx + r8*8]
    mov rsi, [rbp - MC_BADVAL]
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, [rsi + PyStrObject.ob_size]
    jne .mc_dup_pos_next
    add rdi, PyStrObject.data
    add rsi, PyStrObject.data
    push r8
    sub rsp, 8
    extern memcmp
    call memcmp
    add rsp, 8
    pop r8
    test eax, eax
    jz .mc_dup_attr
.mc_dup_pos_next:
    inc r8
    jmp .mc_dup_pos
.mc_dup_kw_init:
    xor r8d, r8d
.mc_dup_kw:
    mov rax, [rbp - MC_KWATTRS]
    cmp r8, [rax + PyTupleObject.ob_size]
    jge .mc_dup_ok
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdi, [rdx + r8*8]
    mov rsi, [rbp - MC_BADVAL]
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, [rsi + PyStrObject.ob_size]
    jne .mc_dup_kw_next
    add rdi, PyStrObject.data
    add rsi, PyStrObject.data
    push r8
    sub rsp, 8
    call memcmp
    add rsp, 8
    pop r8
    test eax, eax
    jz .mc_dup_attr
.mc_dup_kw_next:
    inc r8
    jmp .mc_dup_kw
.mc_dup_ok:
    mov rsi, [rbp - MC_BADVAL]

    ; Resolve attribute through obj_getattr_opt (supports immediate int/float
    ; subjects as well as heap objects, swallowing AttributeError misses).
    mov rdi, [rbp - MC_SUBJ]
    call obj_getattr_opt        ; err: 0 checked below with ERR_PENDING_JUMP
    ERR_PENDING_JUMP
    test rax, rax
    jz .mc_fail                     ; attr not found

    ; Store in result tuple[i] (already owns a ref from tp_getattr)
    mov rcx, [rbp - MC_IDX]
    mov rdx, [rbp - MC_RESULT]
    mov r8, [rdx + PyTupleObject.ob_item]
    mov [r8 + rcx * 8], rax

    inc qword [rbp - MC_IDX]
    jmp .mc_pos_loop

.mc_kw_start:
    ;; --- Keyword loop: j=0..nkw-1 ---
    mov qword [rbp - MC_IDX], 0
.mc_kw_loop:
    mov rcx, [rbp - MC_IDX]
    mov rax, [rbp - MC_KWATTRS]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .mc_success

    ; Get attr name from kw_attrs[j]
    mov r8, [rax + PyTupleObject.ob_item]        ; payloads
    mov rsi, [r8 + rcx*8]                        ; name string

    ; Resolve attribute through obj_getattr_opt (supports immediate int/float).
    mov rdi, [rbp - MC_SUBJ]
    call obj_getattr_opt        ; err: 0 checked below with ERR_PENDING_JUMP
    ERR_PENDING_JUMP
    test rax, rax
    jz .mc_fail                     ; attr not found

    ; Store in result tuple[npos + j]
    mov rcx, [rbp - MC_IDX]
    add rcx, [rbp - MC_NPOS]
    mov rdx, [rbp - MC_RESULT]
    mov r8, [rdx + PyTupleObject.ob_item]
    mov [r8 + rcx * 8], rax

    inc qword [rbp - MC_IDX]
    jmp .mc_kw_loop

.mc_success:
    ; Push result tuple, DECREF inputs
    mov rax, [rbp - MC_RESULT]
    push rax                        ; save result
    push rax                        ; keep rsp 16-byte aligned

    ; DECREF __match_args__ if held
    mov rdi, [rbp - MC_MATCHARGS]
    test rdi, rdi
    jz .mc_success_decref_inputs
    call obj_decref

.mc_success_decref_inputs:
    ; DECREF subject
    mov rdi, [rbp - MC_SUBJ]
    DECREF_V_VM rdi, rsi
    ; DECREF class
    mov rdi, [rbp - MC_CLASS]
    DECREF_REG_VM rdi
    ; DECREF kw_attrs tuple
    mov rdi, [rbp - MC_KWATTRS]
    DECREF_REG_VM rdi

    pop rax
    pop rax                         ; restore result tuple
    VPUSH_PTR rax
    leave
    DISPATCH

.mc_fail:
    ; A subject whose __getattr__ said "absent" by raising AttributeError does
    ; not match, and that AttributeError goes no further: left pending, it
    ; outlived the match statement and was reported at the end of the program.
    extern attr_miss_swallow
    call attr_miss_swallow
    ; DECREF partial result tuple if allocated (tuple_new zeros items,
    ; tuple_dealloc skips NULLs, so partial is safe)
    mov rdi, [rbp - MC_RESULT]
    test rdi, rdi
    jz .mc_fail_matchargs
    call obj_decref

.mc_fail_matchargs:
    ; XDECREF __match_args__ if held
    mov rdi, [rbp - MC_MATCHARGS]
    test rdi, rdi
    jz .mc_fail_decref_inputs
    call obj_decref

.mc_fail_decref_inputs:
    ; DECREF subject
    mov rdi, [rbp - MC_SUBJ]
    DECREF_V_VM rdi, rsi
    ; DECREF class
    mov rdi, [rbp - MC_CLASS]
    DECREF_REG_VM rdi
    ; DECREF kw_attrs tuple
    mov rdi, [rbp - MC_KWATTRS]
    DECREF_REG_VM rdi

    ; Push None
    LOAD_NONE rax
    INCREF_VM rax
    VPUSH_PTR rax
    leave
    DISPATCH

.mc_matchargs_not_tuple:
    ; Its TYPE outlives the release below, so that is what is kept; the class
    ; name goes into the template first, because the class itself is
    ; released too.
    mov rdi, [rbp - MC_BADVAL]
    extern value_type
    call value_type
    mov [rbp - MC_BADTYPE], rax
    mov rdi, [rbp - MC_BADVAL]
    DECREF_V_VM rdi, rsi
    call .mc_class_prefix
    mov rdi, rax
    CSTRING rsi, `.__match_args__ must be a tuple (got \x01)`
    call .mc_append
    jmp .mc_raise_composed

.mc_bad_element:
    ; rsi = the element.  No class name in this one; CPython's wording names
    ; only the element's type.
    mov rdi, rsi
    call value_type
    mov [rbp - MC_BADTYPE], rax
    lea rdi, [rbp - MC_BUF]
    mov byte [rdi], 0
    CSTRING rsi, `__match_args__ elements must be strings (got \x01)`
    call .mc_append

.mc_raise_composed:
    call .mc_release_all
    lea rdi, [rbp - MC_BUF]
    mov rsi, [rbp - MC_BADTYPE]
    extern raise_type_error_with_typename
    call raise_type_error_with_typename

.mc_dup_attr:
    call .mc_class_prefix
    mov rdi, rax
    CSTRING rsi, "() got multiple sub-patterns for attribute"
    call .mc_append
    call .mc_release_all
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - MC_BUF]
    call raise_exception

.mc_too_few_self:
    mov qword [rbp - MC_BADVAL], 1
    jmp .mc_too_few_emit
.mc_too_few:
    ; "<Class>() accepts N positional sub-patterns (M given)".  Two counts
    ; and a name, so the message is composed dynamically.  Reached both when
    ; __match_args__ is shorter than the sub-patterns and when __match_args__
    ; is absent (CPython raises TypeError in both cases).
    mov rsi, [rbp - MC_MATCHARGS]
    xor edx, edx
    test rsi, rsi
    jz .mc_few_save_len
    mov rdx, [rsi + PyTupleObject.ob_size]
.mc_few_save_len:
    mov [rbp - MC_BADVAL], rdx      ; the count, across calls
.mc_too_few_emit:
    call .mc_class_prefix
    mov rdi, rax
    CSTRING rsi, "() accepts "
    call .mc_append
    mov rdi, rax
    mov rsi, [rbp - MC_BADVAL]
    extern msg_append_i64
    call msg_append_i64
    mov rdx, [rbp - MC_BADVAL]      ; how many it accepts, for the plural
    mov rdi, rax
    cmp rdx, 1
    je .mc_few_singular
    CSTRING rsi, " positional sub-patterns ("
    jmp .mc_few_count
.mc_few_singular:
    CSTRING rsi, " positional sub-pattern ("
.mc_few_count:
    call .mc_append
    mov rdi, rax
    mov rsi, [rbp - MC_NPOS]
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, " given)"
    call .mc_append
    call .mc_release_all
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - MC_BUF]
    call raise_exception

;; Writes the matched class's name into MC_BUF and answers the NUL after it.
;; A class with no name leaves the buffer empty, which is the wording without
;; the prefix.
.mc_class_prefix:
    lea rax, [rbp - MC_BUF]
    mov byte [rax], 0
    mov rdx, [rbp - MC_CLASS]
    test rdx, rdx
    jz .mcp_done
    mov rsi, [rdx + PyTypeObject.tp_name]
    test rsi, rsi
    jz .mcp_done
    lea rdi, [rbp - MC_BUF]
    jmp .mc_append
.mcp_done:
    ret

;; .mc_append(rdi = where to write, rsi = a C string) -> rax = the NUL
;; Bounded by the end of MC_BUF; rbt_append_cstr caps at eighty characters,
;; which would cut these messages in half.
.mc_append:
    lea rcx, [rbp - MC_BUF]
    add rcx, MC_BUFLEN - 1
    mov rax, rdi
.mca_loop:
    cmp rax, rcx
    jae .mca_done
    mov dl, [rsi]
    test dl, dl
    jz .mca_done
    mov [rax], dl
    inc rax
    inc rsi
    jmp .mca_loop
.mca_done:
    mov byte [rax], 0
    ret

;; Everything this frame owns, released.  A RAISE abandons the frame, so what
;; is not released here is leaked.
.mc_release_all:
    ; The unwinder cleans the value stack down from PyFrame.disp_sp (saved by
    ; DISPATCH prior to popping this handler's three inputs); republish r13 so
    ; those inputs are not double-freed during unwind.
    PUBLISH_SP_VM
    mov rdi, [rbp - MC_RESULT]
    test rdi, rdi
    jz .mra_no_result
    mov qword [rbp - MC_RESULT], 0
    call obj_decref
.mra_no_result:
    mov rdi, [rbp - MC_MATCHARGS]
    test rdi, rdi
    jz .mra_no_args
    mov qword [rbp - MC_MATCHARGS], 0
    call obj_decref
.mra_no_args:
    mov rdi, [rbp - MC_SUBJ]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - MC_CLASS]
    DECREF_REG_VM rdi
    mov rdi, [rbp - MC_KWATTRS]
    DECREF_REG_VM rdi
    ret

section .rodata
.mc_matchargs_cstr: db "__match_args__", 0
section .text.hot

END_FUNC op_match_class

;; ============================================================================
;; op_call_intrinsic_2(ecx = sel, stack: arg1, arg2 -> res) -> DISPATCH
;; Call 2-arg intrinsic function.
;;
;; Opcode 174: CALL_INTRINSIC_2
;; arg selects the intrinsic.
;; TOS = arg2, TOS1 = arg1
;; Key intrinsics:
;;   1 = INTRINSIC_PREP_RERAISE - set __traceback__
;;   2 = INTRINSIC_TYPEVAR_WITH_BOUND
;;   3 = INTRINSIC_TYPEVAR_WITH_CONSTRAINTS
;;   4 = INTRINSIC_SET_FUNCTION_TYPE_PARAMS
;; ============================================================================
DEF_FUNC_BARE op_call_intrinsic_2
    PUBLISH_FRAME
    cmp ecx, 1
    je .ci2_prep_reraise

    ; PEP 695: 2 = TYPEVAR_WITH_BOUND, 3 = TYPEVAR_WITH_CONSTRAINTS,
    ; 4 = SET_FUNCTION_TYPE_PARAMS.  Both operands go through.
    cmp ecx, 2
    je .ci2_typevar_bound
    cmp ecx, 3
    je .ci2_typevar_constraints
    cmp ecx, 4
    je .ci2_set_type_params

    CSTRING rdi, "CALL_INTRINSIC_2 selector"
    mov esi, ecx
    jmp ci_unsupported

.ci2_typevar_bound:
    CSTRING rdi, "_typevar_with_bound"
    jmp .ci2_typing_two
.ci2_typevar_constraints:
    CSTRING rdi, "_typevar_with_constraints"
    jmp .ci2_typing_two
.ci2_set_type_params:
    CSTRING rdi, "_set_function_type_params"
.ci2_typing_two:
    VPOP rdx                    ; TOS  = the second argument
    VPOP rsi                    ; TOS1 = the first
    push rsi
    push rdx
    call typing_call
    pop rdx
    pop rsi
    test rax, rax
    jz .ci2_typing_failed
    ; Both operands go now.  rdx is caller-saved, so the second is held on
    ; the stack across the first release, beside the result: two words, and
    ; each release's dealloc call stays aligned.
    push rdx                    ; the second operand
    push rax                    ; the result
    mov rdi, rsi
    DECREF_V_VM rdi, rcx
    mov rdi, [rsp + 8]
    DECREF_V_VM rdi, rcx
    pop rax
    add rsp, 8
    VPUSH rax
    DISPATCH
.ci2_typing_failed:
    mov rdi, rsi
    DECREF_V_VM rdi, rcx
    mov rdi, rdx
    DECREF_V_VM rdi, rcx
    jmp eval_exception_unwind

.ci2_prep_reraise:
    ; INTRINSIC_PREP_RERAISE_STAR: TOS = exc_list, TOS1 = orig_exc
    ; Delegate to prep_reraise_star(orig, excs_list)
    VPOP rsi                       ; rsi = exc_list
    VPOP rdi                       ; rdi = orig_exc
    PUBLISH_SP_VM
    call prep_reraise_star
    ERR_NULL eval_exception_unwind
    VPUSH_PTR rax
    DISPATCH
END_FUNC op_call_intrinsic_2

;; ============================================================================
;; typing_call(rdi = a function name in _typing, rsi = a Value, rdx = a second
;;             Value or 0 for a one-argument call)
;;   -> rax = the result as a Value, or 0 with an exception pending
;;
;; PEP 695's intrinsics build TypeVar, ParamSpec, TypeVarTuple and
;; TypeAliasType objects.  None of them needs to be assembly -- they are small
;; objects with a repr, a few read-only attributes, and a value that is not
;; evaluated until it is read -- so they are `lib/_typing.py`, and this is how
;; the bytecode reaches it.  The split is _iocore/_io's and _socketcore/
;; _socket's; the bridge is codec_via_python's, down to parking
;; kw_names_pending across an import that runs whole module bodies.
;;
;; The module object is cached rather than each function: there are seven
;; entry points, and a dict lookup per intrinsic is cheaper than seven cached
;; pointers to keep in step.
;; ============================================================================
TYC_NAME  equ 8
TYC_A     equ 16
TYC_B     equ 24
TYC_FN    equ 32
TYC_KW    equ 40            ; kw_names_pending, set aside across the import
TYC_ARGS  equ 56            ; two Values, the tp_call argument array
TYC_STR   equ 64            ; a name built for a lookup, until released
TYC_FRAME equ 72            ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL typing_call, TYC_FRAME
    push rbx
    mov [rbp - TYC_NAME], rdi
    mov [rbp - TYC_A], rsi
    mov [rbp - TYC_B], rdx

    mov rbx, [rel typing_module]
    test rbx, rbx
    jnz .tyc_have_module

    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - TYC_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    CSTRING rdi, "_typing"
    call str_from_cstr_heap
    mov [rbp - TYC_STR], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    extern import_module
    call import_module          ; err: its 0 is tested below, once the name is released
    mov rbx, rax
    mov rdi, [rbp - TYC_STR]
    call obj_decref

    mov rax, [rbp - TYC_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    test rbx, rbx
    jz .tyc_failed
    mov [rel typing_module], rbx        ; the reference the module table holds

.tyc_have_module:
    mov rdi, [rbp - TYC_NAME]
    call str_from_cstr_heap
    test rax, rax
    jz .tyc_failed
    mov [rbp - TYC_STR], rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get
    ERR_DICT_GET_JUMP
    mov [rbp - TYC_FN], rax
    mov rdi, [rbp - TYC_STR]
    call obj_decref
    cmp qword [rbp - TYC_FN], 0
    je .tyc_missing

    mov rax, [rbp - TYC_A]
    mov [rbp - TYC_ARGS], rax
    mov edx, 1
    mov rax, [rbp - TYC_B]
    test rax, rax
    jz .tyc_one
    mov [rbp - TYC_ARGS + 8], rax
    mov edx, 2
.tyc_one:
    mov rdi, [rbp - TYC_FN]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jz .tyc_missing
    lea rsi, [rbp - TYC_ARGS]
    call rax
    push rax
    sub rsp, 8
    mov rdi, [rbp - TYC_FN]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret

.tyc_missing:
    mov rdi, [rbp - TYC_FN]
    XDECREF_V rdi, rcx
    RAISE exc_SystemError_type, "_typing is missing a PEP 695 constructor"
.tyc_failed:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC typing_call

section .data
; The _typing module, imported on the first PEP 695 intrinsic and kept.
typing_module: dq 0

; Private immortal sentinel passed as the default to mapping.get(k, dummy).
extern object_type
align 8
mk_dummy_sentinel:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0, ob_mutex=0
    dq object_type              ; ob_type
section .text.hot
