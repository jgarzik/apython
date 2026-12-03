; opcodes/load.asm - Opcode handlers that move operands around
;
; LOAD_*, STORE_*/DELETE_*, and the pure stack shuffles POP_TOP, PUSH_NULL,
; COPY and SWAP.  Nothing here computes anything: every handler moves a Value
; between localsplus, a dict, and the value stack.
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

extern dict_get_index
extern dict_get_mro
extern dict_get
extern exc_TypeError_type

section .text

extern eval_dispatch
extern instance_setattr
extern raise_exception
extern obj_incref
extern obj_decref
extern func_type
extern exc_NameError_type
extern exc_AttributeError_type
extern method_new
extern method_type
extern staticmethod_type
extern classmethod_type
extern property_type
extern property_descr_get
extern none_singleton
extern dunder_get
extern dunder_call_3
extern dunder_lookup
extern int_type
extern float_type
extern none_type
extern obj_dealloc
extern opcode_table
extern opcode_dispatch_table

; --- Named frame-layout constants ---

; op_load_attr frame layout (DEF_FUNC op_load_attr, LA_FRAME)
LA_FLAG      equ 8
LA_OBJ       equ 16   ; the object as a Value
LA_NAME      equ 24
LA_ATTR      equ 32   ; the resolved attribute as a Value
LA_FROM_TYPE equ 40
LA_CLASS     equ 48   ; used by classmethod path
LA_WALK      equ 56   ; the MRO cursor while searching the type dicts
LA_TAGTYPE   equ 64   ; the type an immediate resolved to, the walk's origin
LA_OWNMRO    equ 72   ; the attribute came from the CLASS's own MRO
LA_FROMMETA  equ 80   ; type_getattr_meta's out-parameter
LA_FROMINST  equ 88   ; instance_getattr_where's: the INSTANCE dict answered
LA_SAVE      equ 96   ; scratch Value across DECREF calls
LA_PRE_VER   equ 104  ; tp_version snapshot captured before lookup (MT IC install)
LA_FRAME     equ 120  ; + 0 pushes (8 mod 16: handler entered aligned)

; op_load_super_attr frame layout (DEF_FUNC op_load_super_attr, LSA_FRAME)
LSA_SELF     equ 8
LSA_CLASS    equ 16
LSA_NAME     equ 24
LSA_FLAG     equ 32
LSA_ATTR     equ 40
LSA_BIND     equ 48
LSA_ORIGIN   equ 56      ; the MRO super() searches: the instance's, not the class's
LSA_SAVEDEXC equ 64      ; current_exception before the proxy path's lookup
LSA_ARGS     equ 80      ; the two-element array super_construct reads
LSA_SUPER    equ 88      ; PEP 669 global_super operand
LSA_HAS2     equ 96      ; PEP 669 oparg & 2
LSA_FRAME    equ 104     ; + 0 pushes; a handler is entered by jmp, so
                         ; this is 8 mod 16 and not 0

;; ============================================================================
;; op_load_const(ecx = idx, stack: -> co_consts[idx]) -> DISPATCH
;; ============================================================================
DEF_FUNC_BARE op_load_const
    ; ecx = arg (index into co_consts)
    mov r14, [r15 + ThreadState.eval_co_consts]
    mov r14, [r14 + rcx * 8]
    INCREF_V_VM r14, rdx
    DISPATCH_S1
END_FUNC op_load_const

;; ============================================================================
;; op_load_fast(ecx = slot, stack: -> localsplus[slot]) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_load_fast
    ; ecx = arg (slot index in localsplus)
    mov r14, [r12 + PyFrame.localsplus + rcx*8]
    INCREF_V_VM r14, rdx
    DISPATCH_S1
END_FUNC op_load_fast

;; ============================================================================
;; op_load_global - Load global (or builtin) variable by name
;;
;; Python 3.12 encoding:
;;   bit 0 of arg = push-null-before flag
;;   actual name index = arg >> 1
;;
;; Search order: globals dict -> builtins dict
;; Followed by 4 CACHE entries (8 bytes) that must be skipped.
;; ============================================================================
DEF_FUNC_BARE op_load_global
    PUBLISH_FRAME
    ; ecx = arg
    ; Check bit 0: if set, push NULL first
    test ecx, 1
    jz .no_push_null
    VPUSH_NULL
.no_push_null:
    ; Name index = arg >> 1
    shr ecx, 1
    ; Get name string from co_names (payload array)
    shl ecx, 3
    LOAD_CO_NAMES rdi
    mov rdi, [rdi + rcx]       ; rdi = name (PyStrObject*)

    ; Save name on the regular stack for retry.  Twice: this handler carves no
    ; frame, so a lone push leaves every call below it 8 out.
    push rdi
    push rdi

    ; In free-threaded mode, use dict_get directly (returns owned ref under
    ; OBJ_LOCK) instead of reading entries[idx] unlocked or installing ICs.
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .lg_threaded

    ; Try globals first: dict_get_index(globals, name) -> slot or -1
    mov rdi, [r12 + PyFrame.globals]
    mov rsi, [rsp]             ; rsi = name
    call dict_get_index
    ERR_DICT_IDX_JUMP
    cmp rax, -1
    je .try_builtins

    ; Found in globals.  Read the value through the FULL 64-bit index; the
    ; inline cache stores only 16 bits, so namespaces past 65,535 entries stay
    ; on this generic path.
    mov rsi, [r12 + PyFrame.globals]
    mov rdi, [rsi + PyDictObject.entries]
    imul rdx, rax, DICT_ENTRY_SIZE
    add rdi, rdx               ; rdi = entry ptr

    ; Specialize to LOAD_GLOBAL_MODULE when the index fits and the key IS the
    ; name object, which is what that handler's guard compares.
    cmp rax, 0xFFFF
    ja .lg_mod_generic
    mov rdx, [rsp]
    cmp [rdi + DictEntry.key], rdx
    jne .lg_mod_generic
    or dword [rsi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    mov word [rbx], 1          ; CACHE[0] = published as MODULE
    mov word [rbx + 2], ax     ; CACHE[1] = index
    mov byte [rbx - 2], OP_LOAD_GLOBAL_MODULE
.lg_mod_generic:
    mov rax, [rdi + DictEntry.value]
    add rsp, 16                ; discard the saved name and its pad
    jmp .lg_push_result

.lg_threaded:
%ifdef NO_THREADED_IC
    mov rdi, [r12 + PyFrame.globals]
    mov rsi, [rsp]
    call dict_get
    ERR_DICT_GET .lg_threaded_exc
    test rax, rax
    jnz .lg_threaded_found
    mov rdi, [r12 + PyFrame.builtins]
    mov rsi, [rsp]
    call dict_get
    ERR_DICT_GET .lg_threaded_exc
    test rax, rax
    jz .not_found
.lg_threaded_found:
    add rsp, 16
    VPUSH rax
    add rbx, 8
    DISPATCH
%else
    mov rdi, [r12 + PyFrame.globals]
    mov rsi, [rsp]
    extern dict_get_with_index
    call dict_get_with_index
    test rax, rax
    jnz .lg_mt_mod_found
    cmp rdx, -2
    je .lg_threaded_exc
    ; Miss in globals: rcx holds globals->dk_version captured under OBJ_LOCK.
    mov [rsp + 8], rcx
    mov rdi, [r12 + PyFrame.builtins]
    mov rsi, [rsp]
    call dict_get_with_index
    test rax, rax
    jnz .lg_mt_bi_found
    cmp rdx, -2
    je .lg_threaded_exc
    jmp .not_found

.lg_mt_mod_found:
    cmp rdx, 0xFFFF
    ja .lg_mt_push
    cmp rcx, [rsp]
    jne .lg_mt_push
    mov rdi, [r12 + PyFrame.globals]
    lock or dword [rdi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    extern ic_spec_lock
    RT_LOCK ic_spec_lock
    cmp word [rbx], 0
    je .lg_mt_mod_write
    mov byte [rbx - 2], OP_LOAD_GLOBAL
    push rax
    push rdx
    extern ic_read_quiesce
    call ic_read_quiesce
    pop rdx
    pop rax
.lg_mt_mod_write:
    mov word [rbx], 1          ; CACHE[0] = published as MODULE
    mov word [rbx + 2], dx     ; CACHE[1] = dense index
    mov byte [rbx - 2], OP_LOAD_GLOBAL_MODULE
    RT_UNLOCK ic_spec_lock
    jmp .lg_mt_push

.lg_mt_bi_found:
    cmp rdx, 0xFFFF
    ja .lg_mt_push
    cmp rcx, [rsp]
    jne .lg_mt_push
    mov rdi, [r12 + PyFrame.builtins]
    lock or dword [rdi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    extern ic_spec_lock
    RT_LOCK ic_spec_lock
    cmp word [rbx], 0
    je .lg_mt_bi_write
    mov byte [rbx - 2], OP_LOAD_GLOBAL
    push rax
    push rdx
    extern ic_read_quiesce
    call ic_read_quiesce
    pop rdx
    pop rax
.lg_mt_bi_write:
    mov rsi, [rsp + 8]         ; saved globals->dk_version
    mov dword [rbx + 4], esi   ; CACHE[2..3] = low 32 bits (seq)
    mov word [rbx + 2], dx     ; CACHE[1] = dense index into builtins
    shr rsi, 40
    or si, 0x8000              ; bit 15 = published as BUILTIN + thread id
    mov word [rbx], si         ; CACHE[0] = (tid | 0x8000)
    mov byte [rbx - 2], OP_LOAD_GLOBAL_BUILTIN
    RT_UNLOCK ic_spec_lock

.lg_mt_push:
    add rsp, 16
    mov r14, rax
    add rbx, 8
    DISPATCH_S1
%endif
.lg_threaded_exc:
    add rsp, 16
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.try_builtins:
    ; Try builtins: dict_get_index(builtins, name) -> slot or -1
    mov rdi, [r12 + PyFrame.builtins]
    pop rsi                    ; rsi = name
    push rsi                   ; save name for error message
    call dict_get_index
    ERR_DICT_IDX_JUMP
    cmp rax, -1
    je .not_found

    ; Found in builtins: the value through the full index, as above.
    mov rsi, [r12 + PyFrame.builtins]
    mov rdi, [rsi + PyDictObject.entries]
    imul rdx, rax, DICT_ENTRY_SIZE
    add rdi, rdx               ; rdi = entry ptr

    ; Specialize to LOAD_GLOBAL_BUILTIN on the same two conditions.  The
    ; cache holds [+0]=(tid|0x8000), [+2]=index, [+4]=globals dk_version lo32.
    cmp rax, 0xFFFF
    ja .lg_bi_generic
    mov rdx, [rsp]
    cmp [rdi + DictEntry.key], rdx
    jne .lg_bi_generic
    or dword [rsi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    mov word [rbx + 2], ax     ; CACHE[1] = index
    mov rdx, [r12 + PyFrame.globals]
    mov rdx, [rdx + PyDictObject.dk_version]
    mov dword [rbx + 4], edx   ; CACHE[2..3] = globals version lo32
    shr rdx, 40
    or dx, 0x8000
    mov word [rbx], dx         ; CACHE[0] = (tid | 0x8000)
    mov byte [rbx - 2], OP_LOAD_GLOBAL_BUILTIN
.lg_bi_generic:
    mov rax, [rdi + DictEntry.value]
    add rsp, 16                ; discard the saved name and its pad
    jmp .lg_push_result

.not_found:
    pop rdi                    ; name (PyStrObject*)
    add rsp, 8                 ; and its pad
    call raise_name_not_defined
    ; (does not return)

.lg_push_result:
    ; rax is the Value straight out of the dict entry; bump refcount and push.
    INCREF_V_VM rax, rdx
    VPUSH rax
    ; Skip 4 CACHE entries = 8 bytes
    add rbx, 8
    DISPATCH
END_FUNC op_load_global


;; ============================================================================
;; op_load_name - Load name from locals -> globals -> builtins
;;
;; Similar to LOAD_GLOBAL but checks locals dict first.
;; ============================================================================
DEF_FUNC_BARE op_load_name
    PUBLISH_FRAME
    ; ecx = arg (index into co_names)
    shl ecx, 3                ; payload array: 8-byte stride
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rcx]       ; rsi = name (PyStrObject*)
    sub rsp, 8                 ; pad: rsp is 16-aligned on entry to a
                               ; handler, so a call needs an even push list
    push rsi                   ; save name

    ; Check if frame has a locals dict
    mov rdi, [r12 + PyFrame.locals]
    test rdi, rdi
    jz .try_globals

    ; ...and it need not BE a dict: exec() takes any mapping, and a class body
    ; runs in whatever __prepare__ returned.  Handing one of those to dict_get
    ; probed the object's header as a hash table.
    ;
    ; A dict SUBCLASS keeps the direct read, where CPython's PyDict_CheckExact
    ; sends it through PyObject_GetItem.  It cannot go the other way here: a
    ; builtin __getitem__ reports a miss by RAISING, which in this tree is a
    ; non-local jump into the unwinder, so the KeyError could not be absorbed
    ; -- `class Enum(metaclass=EnumType)` died on `__name__`.  The cost is
    ; that a dict subclass overriding __getitem__ is not consulted; ROADMAP.md
    ; carries it.
    extern dict_type
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rdx, .locals_mapping

    ; Try locals first: dict_get(locals, name)
    mov rsi, [rsp]             ; rsi = name
    call dict_get
    ERR_DICT_GET_JUMP
    test rax, rax               ; dict_get returns a Value, and 0 on a miss
    jnz .found
    jmp .try_globals

.locals_mapping:
    mov rsi, [rsp]             ; rsi = name
    extern mapping_getitem_opt
    call mapping_getitem_opt    ; err: 0, absent or raised, falls through `jnz .found_owned`
    test rax, rax
    jnz .found_owned
    ; A miss RAISES for a mapping of its own, where a dict answers NULL.
    ; CPython clears a KeyError and lets anything else through; clearing
    ; whatever it was keeps the mapping's exception out of a name lookup that
    ; then succeeds in globals or in builtins.
    ;
    ; Only a KeyError, now: a builtin __getitem__ RETURNS its refusal, so the
    ; TypeError a str or a list namespace answers a name with arrives here
    ; too, and clearing it left the class body running in something that is
    ; not a mapping at all.
    mov rdi, [r15 + ThreadState.current_exception]
    test rdi, rdi
    jz .try_globals
    extern exc_isinstance
    extern exc_KeyError_type
    lea rsi, [rel exc_KeyError_type]
    call exc_isinstance     ; err: a static type is never refused
    test eax, eax
    jz .locals_mapping_raised
    mov rdi, [r15 + ThreadState.current_exception]
    mov qword [r15 + ThreadState.current_exception], 0
    call obj_decref

.try_globals:
    ; Try globals: dict_get(globals, name)
    mov rdi, [r12 + PyFrame.globals]
    mov rsi, [rsp]             ; rsi = name
    call dict_get
    ERR_DICT_GET_JUMP
    test rax, rax               ; dict_get returns a Value, and 0 on a miss
    jnz .found

    ; Try builtins: dict_get(builtins, name)
    mov rdi, [r12 + PyFrame.builtins]
    pop rsi                    ; rsi = name
    push rsi                   ; save for error message
    call dict_get
    ERR_DICT_GET_JUMP
    test rax, rax               ; dict_get returns a Value, and 0 on a miss
    jnz .found

    ; Not found in any dict - raise NameError with name
    pop rdi                    ; name (PyStrObject*)
    add rsp, 8                 ; the pad; this does not return
    call raise_name_not_defined
    ; (does not return)

.found_owned:
    ; mapping_getitem_opt already handed over a reference of its own.
    add rsp, 16                ; discard saved name and the pad
    VPUSH rax
    DISPATCH

.locals_mapping_raised:
    add rsp, 16                ; the name and the pad
    jmp eval_exception_unwind

.found:
    add rsp, 16                ; discard saved name and the pad
.found_no_pop:
    ; dict_get already returns an owned Value.
    VPUSH rax
    DISPATCH
END_FUNC op_load_name

;; ============================================================================
;; op_load_build_class(stack: -> __build_class__) -> DISPATCH
;;
;; Opcode 71: LOAD_BUILD_CLASS
;; Pushes the __build_class__ function from the global build_class_obj.
;; ============================================================================
extern build_class_obj

DEF_FUNC_BARE op_load_build_class
    mov rax, [rel build_class_obj]
    INCREF_OBJ_VM rax, rdx
    VPUSH_PTR rax
    DISPATCH
END_FUNC op_load_build_class

;; ============================================================================
;; op_load_attr(ecx = (idx<<1)|method, stack: obj -> [self|NULL,] attr) -> DISPATCH
;;
;; Python 3.12 LOAD_ATTR (opcode 106):
;;   ecx = arg
;;   name_index = ecx >> 1
;;   flag = ecx & 1
;;
;; Pop obj from value stack, look up attr by name on obj.
;; flag=0: push attr, DECREF obj
;; flag=1: method-style load:
;;   If attr is a function: push obj as self, push attr
;;   Else: push NULL, push attr, DECREF obj
;;
;; Followed by 9 CACHE entries (18 bytes) that must be skipped.
;; ============================================================================
extern module_type
extern classmethod_type
extern staticmethod_type
DEF_FUNC op_load_attr, LA_FRAME
    PUBLISH_FRAME

    ; Extract flag and name_index
    mov eax, ecx
    and eax, 1
    mov [rbp - LA_FLAG], rax
    mov qword [rbp - LA_FROM_TYPE], 0
    mov qword [rbp - LA_FROMINST], 0
    ; Only the tp_getattr path below has an opinion about which MRO answered.
    ; Every other road to .la_property_run would read this slot as whatever the
    ; last call left on the stack.
    mov qword [rbp - LA_OWNMRO], 0

    shr ecx, 1              ; name_index
    mov eax, ecx
    shl eax, 3              ; payload array: 8-byte stride
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rax]    ; name string
    mov [rbp - LA_NAME], rsi

    ; Pop obj (Value)
    VPOP rdi
    mov [rbp - LA_OBJ], rdi
    ; Only the type_getattr path writes this, and every other path reads it
    ; as "the class's own mro answered", which is what 0 means.
    mov qword [rbp - LA_FROMMETA], 0

    ; Dispatch on obj kind — resolve non-pointer immediates to their type
    V_TEST_PTR rdi, rax
    jbe .la_is_ptr
    V_IS_INT rdi, rax
    jae .la_resolve_int
    V_IS_FLOAT rdi, rax
    jb .la_resolve_float
    jmp .la_attr_error

    ; --- Non-pointer resolution: look up attr in type's tp_getattr or tp_dict ---
.la_resolve_int:
    lea r8, [rel int_type]
    jmp .la_resolve_tag_type

.la_resolve_float:
    lea r8, [rel float_type]

.la_resolve_tag_type:
    ; r8 = type object for the non-pointer value.  Record it before anything
    ; else: an immediate has no ob_type, so this is the only thing the
    ; descriptor branches below can use as "the type of the object".
    mov [rbp - LA_TAGTYPE], r8
    ; First try tp_getattr
    mov rax, [r8 + PyTypeObject.tp_getattr]
    test rax, rax
    jz .la_resolve_tag_dict
    ; Call tp_getattr(self Value, name).  Passing the full Value (a pointer is
    ; its own Value) lets one tp_getattr serve immediates, heap objects, and
    ; subclasses alike (e.g. int and float).
    mov rdi, [rbp - LA_OBJ]
    mov rsi, [rbp - LA_NAME]
    call rax
    ERR_PENDING_JUMP
    test rax, rax
    jz .la_resolve_tag_dict     ; found nothing: the tp_dicts still might
    mov [rbp - LA_ATTR], rax
    jmp .la_got_attr

.la_resolve_tag_dict:
    ; No tp_getattr: walk the MRO's tp_dicts, so an immediate reaches what
    ; object supplies too -- `(1).__eq__` lives there and nowhere else.
    ;
    ; The type comes back out of the frame rather than out of r8.  One of the
    ; two ways in is the `jz` after `call rax` above, and that call is an
    ; ordinary one: r8 is caller-saved, so by here it holds whatever the
    ; tp_getattr left behind -- ap_strcmp leaves 0x8080808080808080 -- and the
    ; walk below dereferenced it.  `.la_resolve_tag_type` stored the type at
    ; LA_TAGTYPE on the way in, before either path diverged.
    mov r8, [rbp - LA_TAGTYPE]
    mov [rbp - LA_WALK], r8
.la_tag_loop:
    mov rax, [rbp - LA_WALK]
    test rax, rax
    jz .la_attr_error
    mov rax, [rax + PyTypeObject.tp_dict]
    test rax, rax
    jz .la_tag_next
    mov rdi, rax
    mov rsi, [rbp - LA_NAME]
    call dict_get_mro
    test rax, rax
    jnz .la_tag_found
.la_tag_next:
    mov rax, [rbp - LA_WALK]
    MRO_NEXT rax, [rbp - LA_TAGTYPE]
    mov [rbp - LA_WALK], rax
    jmp .la_tag_loop
.la_tag_found:
    mov [rbp - LA_ATTR], rax
    mov qword [rbp - LA_FROM_TYPE], 1
    jmp .la_got_attr

.la_is_ptr:
    ; Look up attribute; snapshot pre-lookup tp_version so MT IC installs can
    ; verify no type_setattr occurred between lookup and CACHE publication.
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    mov [rbp - LA_PRE_VER], rdx
    mov rax, [rax + PyTypeObject.tp_getattr]
    test rax, rax
    jz .la_try_dict

    ; Call tp_getattr(obj, name)
    ; tp_getattr handles all descriptor/binding logic (staticmethod, classmethod,
    ; property, method binding). Result is fully resolved.
    mov qword [rbp - LA_OWNMRO], 0
    mov rdi, [rbp - LA_OBJ]
    mov rsi, [rbp - LA_NAME]
    ; type_getattr can say WHICH MRO answered -- the class's own or its
    ; metatype's -- and the property arm below needs to know.
    extern type_getattr
    extern type_getattr_meta
    lea rdx, [rel type_getattr]
    cmp rax, rdx
    je .la_call_type_getattr
    ; A heaptype instance answers through instance_getattr_where so we know
    ; whether the result came from the INSTANCE dict: values stored in an
    ; instance dict (such as a property object) bypass the descriptor protocol.
    extern instance_getattr
    extern instance_getattr_where
    lea r10, [rel instance_getattr_where]
    lea rdx, [rel instance_getattr]
    cmp rax, rdx
    je .la_call_where
    extern exc_getattr
    extern exc_getattr_where
    lea rdx, [rel exc_getattr]
    cmp rax, rdx
    jne .la_call_getattr
    lea r10, [rel exc_getattr_where]
.la_call_where:
    lea rdx, [rbp - LA_FROMINST]
    ; Ask for a method UNBOUND.  .la_unwrap_bound_method below takes a bound
    ; method apart into [func, self] two instructions later, so building one
    ; here is a gc_alloc, a gc_track, two increfs and an immediate dealloc for
    ; nothing.  obj_getattr_opt shares this entry and asks for 0, because
    ; getattr(c, 'm') must still answer a bound method.
    mov ecx, 1
    call r10
    GETATTR_HOOK_SKIP .la_getattr_done_v
    ERR_PENDING_JUMP
    jmp .la_getattr_done_v
.la_call_type_getattr:
    mov qword [rbp - LA_FROMMETA], 0
    lea rdx, [rbp - LA_FROMMETA]
    call type_getattr_meta
    GETATTR_HOOK_SKIP .la_tgm_ok
    ERR_PENDING_JUMP
.la_tgm_ok:
    test rax, rax
    jz .la_try_dict
    cmp qword [rbp - LA_FROMMETA], 0
    jne .la_getattr_done
    mov qword [rbp - LA_OWNMRO], 1
    jmp .la_getattr_done
.la_call_getattr:
    ; A MODULE's tp_getattr reads the module's own dict, which is INSTANCE
    ; storage: CPython's module_getattro hands the value back as it stands, so
    ; a staticmethod in a module dict is a staticmethod object and not the
    ; function inside it.  The descriptor block below ran over it and unwrapped
    ; it -- and lib/select.py keeps one there on purpose, because CPython's
    ; select.select is a C function that does NOT bind when a class body stores
    ; it, which is exactly what Lib/selectors.py does with it.
    extern module_getattr
    lea rdx, [rel module_getattr]
    cmp rax, rdx
    je .la_getattr_as_is
    ; So does a SUPER's: super_lookup has already run the whole descriptor
    ; protocol against __self__, and what it answers is final.  Running the
    ; block below again bound `super(C, C).prop` -- the property itself, as
    ; CPython answers it -- to the super object and called the getter on it.
    extern super_getattr_value
    lea rdx, [rel super_getattr_value]
    cmp rax, rdx
    je .la_getattr_as_is
    extern generic_alias_getattr
    lea rdx, [rel generic_alias_getattr]
    cmp rax, rdx
    je .la_getattr_as_is
    extern descr_func_attr
    lea rdx, [rel descr_func_attr]
    cmp rax, rdx
    je .la_getattr_as_is
    extern property_getattr
    lea rdx, [rel property_getattr]
    cmp rax, rdx
    jne .la_getattr_go
.la_getattr_as_is:
    mov qword [rbp - LA_FROMINST], 1
.la_getattr_go:
    call rax
    GETATTR_HOOK_SKIP .la_ga_ok
    ERR_PENDING_JUMP
.la_ga_ok:
    test rax, rax
    jz .la_try_dict             ; tp_getattr returned NULL — fallback to tp_dict
    jmp .la_getattr_done

.la_getattr_done_v:
    ; instance_getattr_where hands back a Value, and a NULL one means it found
    ; nothing -- 0 is the only NULL encoding.  Unless attr_error_pending says
    ; it installed an AttributeError on the way: an unassigned __slots__ slot,
    ; or a __getattr__ that said "absent".  The class dict was already asked,
    ; and asking again finds the slot's member descriptor and hands THAT back.
    test rax, rax
    jnz .la_gdv_found
    cmp qword [r15 + ThreadState.attr_error_pending], 0
    je .la_try_dict
    cmp qword [r15 + ThreadState.current_exception], 0
    je .la_try_dict
    jmp .la_no_such_attr
.la_gdv_found:
    cmp qword [rbp - LA_FROMINST], 2
    je .la_getattr_unbound

.la_getattr_done:
    mov [rbp - LA_ATTR], rax
    ; LA_FROM_TYPE stays 0 — tp_getattr already handled binding
    jmp .la_got_attr

.la_getattr_unbound:
    ; A function from the type, handed over unbound at our own request.  That
    ; is exactly what .la_try_dict's own answer looks like, so it joins the
    ; same path: LA_FROM_TYPE says the descriptor and binding rules apply, and
    ; the descriptor block is skipped because a function is none of
    ; staticmethod, classmethod, property or getset and its type is not a
    ; heaptype.
    mov qword [rbp - LA_FROMINST], 0
    mov qword [rbp - LA_FROM_TYPE], 1
    mov [rbp - LA_ATTR], rax
    jmp .la_check_flag

.la_try_dict:
    ; Reset LA_FROMINST: tp_getattr missed, so anything found in the type's
    ; MRO dict IS a class attribute and must run the descriptor protocol.
    mov qword [rbp - LA_FROMINST], 0
    ; No tp_getattr, or it found nothing: ask the class what it defines for
    ; this name.  Reading only the exact type's dict hid everything object
    ; supplies -- `[].__len__` and `None.__new__` among them -- so this is an
    ; MRO walk, and type_lookup_cached is that walk with the answer kept
    ; against the class's version.
    mov rdi, [rbp - LA_OBJ]
    mov rdi, [rdi + PyObject.ob_type]
    mov rsi, [rbp - LA_NAME]
    extern type_lookup_cached
    call type_lookup_cached     ; rax = owned Value (or 0), rcx = owner
    test rax, rax
    jz .la_attr_error
.la_dict_found:
    ; type_lookup_cached already returns an owned reference.
    mov [rbp - LA_ATTR], rax
    mov qword [rbp - LA_FROM_TYPE], 1
    jmp .la_got_attr

.la_attr_error:
    ; Last: the attributes every object has -- __class__, __dict__ -- which
    ; no individual tp_getattr provides.  A type that defines one itself has
    ; already been consulted above and wins.
    mov rdi, [rbp - LA_OBJ]
    mov rsi, [rbp - LA_NAME]
    extern obj_generic_attr
    call obj_generic_attr
    test rax, rax
    jz .la_no_such_attr
    mov [rbp - LA_ATTR], rax
    mov qword [rbp - LA_FROM_TYPE], 0
    jmp .la_got_attr

.la_no_such_attr:
    mov rdi, [rbp - LA_OBJ]
    mov rsi, [rbp - LA_NAME]
    extern raise_no_attribute
    xor edx, edx
    call raise_no_attribute

.la_got_attr:
    ; The descriptor protocol applies only to type attributes.  A value held
    ; in the INSTANCE dict is returned as-is (matching CPython's
    ; object.__getattribute__).
    cmp qword [rbp - LA_FROMINST], 0
    jne .la_check_flag

    ; === Descriptor protocol: check for staticmethod/classmethod ===
    mov rax, [rbp - LA_ATTR]   ; attr Value
    V_TEST_PTR rax, rcx
    ja .la_check_flag          ; not a heap pointer — skip descriptor check
    mov rcx, [rax + PyObject.ob_type]

    lea rdx, [rel staticmethod_type]
    cmp rcx, rdx
    je .la_handle_staticmethod

    lea rdx, [rel classmethod_type]
    cmp rcx, rdx
    je .la_handle_classmethod

    lea rdx, [rel property_type]
    cmp rcx, rdx
    je .la_handle_property

    extern getset_descr_type
    lea rdx, [rel getset_descr_type]
    cmp rcx, rdx
    je .la_handle_getset

    ; General descriptor protocol: check for __get__ on attr's type
    ; Only check if attr's type is a heaptype (user-defined descriptor), or a
    ; static one that says it is a descriptor -- `super` is the only such.
    mov rdx, [rcx + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE | TYPE_FLAG_DESCRIPTOR
    jz .la_check_flag

    ; Check if attr's type has __get__
    mov rdi, rcx               ; attr's type
    lea rsi, [rel dunder_get]
    extern dunder_exists
    call dunder_exists
    test eax, eax
    jz .la_check_flag          ; no __get__, treat normally

    ; Has __get__!  Which two arguments it gets depends on where the lookup
    ; started.  `obj.x` is __get__(obj, type(obj)); `C.x` is __get__(None, C),
    ; and CPython's type.__getattribute__ is what draws that line.  Passing
    ; the class as the instance and the METAclass as the owner made every
    ; descriptor that distinguishes the two answer the wrong case -- enum's
    ; property looks the name up in the instance's value rather than handing
    ; back the member, which is what stopped `import enum`'s users working.
    ;
    ; The test is TYPE_FLAG_METATYPE on the object's own type, not a compare
    ; against type_type: a class built by a metaclass of its own is still a
    ; class.  And the descriptor has to have come from the class's OWN mro --
    ; one found on the metatype is an ordinary instance access, where the
    ; class IS the instance.
    mov rsi, [rbp - LA_OBJ]    ; obj (Value)
    V_TEST_PTR rsi, rcx
    ja .la_descr_imm_args
    mov rdx, [rsi + PyObject.ob_type] ; type(obj)
    cmp qword [rbp - LA_FROMMETA], 0
    jne .la_descr_have_args
    test qword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .la_descr_have_args
    mov rdx, rsi               ; owner = the class
    LOAD_NONE rsi              ; instance = None
    jmp .la_descr_have_args
.la_descr_imm_args:
    mov rdx, [rbp - LA_TAGTYPE]
.la_descr_have_args:
    mov rdi, [rbp - LA_ATTR]   ; descriptor (attr)
    lea rcx, [rel dunder_get]
    call dunder_call_3          ; err: .la_propagate, once both are released
    mov [rbp - LA_SAVE], rax

    ; DECREF descriptor wrapper
    mov rdi, [rbp - LA_ATTR]
    call obj_decref
    ; DECREF obj
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi

    mov rax, [rbp - LA_SAVE]
    ; As above: a user __get__ that raised returns 0, and pushing it lost
    ; the exception.
    test rax, rax
    jz .la_propagate
    cmp qword [rbp - LA_FLAG], 0
    jne .la_descr_get_flag1
    VPUSH rax
    jmp .la_done

.la_descr_get_flag1:
    ; flag=1: push NULL + result
    VPUSH_NULL
    VPUSH rax
    jmp .la_done

.la_handle_getset:
    ; A getset descriptor found on the object's TYPE reads through its getter.
    ; Reached any other way it is itself the answer -- `int.real` comes back
    ; out of int's own dict through type_getattr, which is exactly what
    ; CPython's __get__(None, type) hands back.
    cmp qword [rbp - LA_FROM_TYPE], 0
    je .la_check_flag
    mov rdi, [rbp - LA_ATTR]
    mov rsi, [rbp - LA_OBJ]
    extern getset_descr_get
    call getset_descr_get       ; -> a Value
    ERR_NULL_JUMP
    mov [rbp - LA_SAVE], rax
    mov rdi, [rbp - LA_ATTR]
    call obj_decref             ; the descriptor, INCREF'd by the dict walk
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi
    mov rax, [rbp - LA_SAVE]
    cmp qword [rbp - LA_FLAG], 0
    jne .la_getset_flag1
    VPUSH rax
    jmp .la_done
.la_getset_flag1:
    VPUSH_NULL
    VPUSH rax
    jmp .la_done

.la_check_flag:
    ; Check flag
    cmp qword [rbp - LA_FLAG], 0
    jne .la_method_load

    ; flag=0: simple attribute load
    ; If attr came from type dict and is callable, create bound method
    cmp qword [rbp - LA_FROM_TYPE], 0
    je .la_try_ic_instance
    mov rax, [rbp - LA_ATTR]
    V_TEST_PTR rax, rcx
    ja .la_simple_push          ; not a heap pointer
    mov rcx, [rax + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_call]
    test rcx, rcx
    jz .la_simple_push

    ; Create bound method(func=attr, self=obj).  im_self stores a Value, so an
    ; immediate binds just like a heap object (e.g. `(7).bit_length`).
    mov rdi, [rbp - LA_ATTR]   ; func
    mov rsi, [rbp - LA_OBJ]    ; self Value
    call method_new
    VPUSH_PTR rax

    ; DECREF the raw func (method_new INCREFed it)
    mov rdi, [rbp - LA_ATTR]
    call obj_decref
    ; DECREF obj (method_new INCREFed it)
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi
    jmp .la_done

.la_try_ic_instance:
    ; The attribute came out of the instance dict, and this site asked for a
    ; plain load.  That is what opcode 204 caches: the class, the name, and
    ; the dense index the name sits at.
    cmp qword [rbp - LA_FROMINST], 0
    je .la_simple_push
    mov rdi, [rbp - LA_OBJ]
    V_TEST_PTR rdi, rax
    ja .la_simple_push
    mov rax, [rdi + PyObject.ob_type]
    ; A __getattribute__ of the class's own runs instead of all of this.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN
    jnz .la_simple_push
    ; The version is what the handler guards on, so a type without one -- a
    ; static type, whose instances have no instance dict anyway -- cannot be
    ; cached.
    mov rcx, [rax + PyTypeObject.tp_flags]
    shr rcx, TYPE_VERSION_SHIFT
    test ecx, ecx
    jz .la_simple_push
    mov [rbp - LA_TAGTYPE], rax    ; the type, held across the calls below

    ; Check per-name whether anything in the MRO can outrank the instance dict
    ; (rather than blocking the entire class on TYPE_FLAG_MRO_HAS_DATA_DESCR).
    ; This runs once at install time and is guarded by the type version, which
    ; bumps whenever a class or base mutates.
    ;
    ; attr_may_be_data_descr, not attr_is_data_descr: a descriptor's own type
    ; can gain __set__ long afterwards, and that write refreshes the
    ; DESCRIPTOR's type, not the class holding it.  The over-approximation
    ; refuses anything whose type is a heaptype, and a static type cannot gain
    ; __set__ at all -- so what it lets through can never become one.
    mov rdi, rax
    mov rsi, [rbp - LA_NAME]
    call type_lookup_cached        ; rax = owned Value (or 0)
    V_TEST_PTR rax, rdx
    ja .la_ic_name_free            ; absent or immediate (never a descriptor)
    push rax
    sub rsp, 8
    mov rdi, rax
    extern attr_may_be_data_descr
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
    jnz .la_simple_push
.la_ic_name_free:
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .la_simple_push
%else
    jne .la_ic_inst_mt
%endif

    mov rdi, [rbp - LA_OBJ]
    LOAD_INST_DICT rsi, rdi, .la_simple_push
    test rsi, rsi
    jz .la_simple_push
    mov rdi, rsi
    mov rsi, [rbp - LA_NAME]
    extern dict_get_index
    call dict_get_index
    ERR_DICT_IDX_JUMP
    cmp rax, -1
    je .la_simple_push             ; gone already: do not cache a miss
    cmp rax, 0xFFFF
    ja .la_simple_push             ; the index does not fit the cache

    ; Ensure stored dict key matches co_names by pointer identity.
    mov rdi, [rbp - LA_OBJ]
    LOAD_INST_DICT rsi, rdi, .la_simple_push   ; rsi did not survive the call
    mov rcx, [rsi + PyDictObject.entries]
    imul rdx, rax, DICT_ENTRY_SIZE
    add rcx, rdx
    mov rdx, [rbp - LA_NAME]
    cmp rdx, [rcx + DictEntry.key]
    jne .la_simple_push

    mov word [rbx + 4], ax         ; CACHE[+4] = dense index
    mov rcx, [rbp - LA_TAGTYPE]
    mov rcx, [rcx + PyTypeObject.tp_flags]
    shr rcx, TYPE_VERSION_SHIFT
    mov dword [rbx], ecx           ; CACHE[+0] = the type's version
    mov byte [rbx - 2], OP_LOAD_ATTR_INSTANCE_VALUE
    jmp .la_simple_push

%ifndef NO_THREADED_IC
.la_ic_inst_mt:
    ; Pin plain instance dict under OBJ_LOCK inst, then look up index+key
    ; atomically via dict_get_with_index.
    mov rdi, [rbp - LA_OBJ]
    OBJ_LOCK rdi
    LOAD_INST_DICT rsi, rdi, .la_ic_inst_mt_unlock
    test rsi, rsi
    jz .la_ic_inst_mt_unlock
    extern dict_type
    lea rax, [rel dict_type]
    cmp [rsi + PyObject.ob_type], rax
    jne .la_ic_inst_mt_unlock
    INCREF_OBJ_VM rsi, rdx
    OBJ_UNLOCK rdi

    ; rsi = pinned plain dict; save it in LA_SAVE across dict_get_with_index.
    mov [rbp - LA_SAVE], rsi
    mov rdi, rsi
    mov rsi, [rbp - LA_NAME]
    extern dict_get_with_index
    call dict_get_with_index       ; rax=val(owned), rdx=idx, rcx=stored key
    test rax, rax
    jz .la_ic_inst_mt_miss
    ; Check index <= 0xFFFF and key pointer identity; release lookup value.
    xor r8d, r8d                   ; r8d = 1 if cacheable
    cmp rdx, 0xFFFF
    ja .la_ic_inst_mt_drop_val
    cmp rcx, [rbp - LA_NAME]
    jne .la_ic_inst_mt_drop_val
    mov r8d, 1
.la_ic_inst_mt_drop_val:
    push rdx                       ; save dense index
    push r8                        ; save cacheable flag (2 pushes = 16-aligned)
    mov rdi, rax
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - LA_SAVE]
    call obj_decref
    pop r8
    pop rdx
    test r8d, r8d
    jz .la_simple_push

    ; Verify tp_version is unchanged since pre-lookup snapshot.
    mov rcx, [rbp - LA_TAGTYPE]
    mov rcx, [rcx + PyTypeObject.tp_flags]
    shr rcx, TYPE_VERSION_SHIFT
    test ecx, ecx
    jz .la_simple_push
    cmp rcx, [rbp - LA_PRE_VER]
    jne .la_simple_push

    extern ic_spec_lock
    RT_LOCK ic_spec_lock
    cmp dword [rbx], 0
    jne .la_ic_inst_mt_spec_unlock ; already published in MT: keep immutable
    mov word [rbx + 4], dx         ; CACHE[+4] = dense index
    mov dword [rbx], ecx           ; CACHE[+0] = type version
    mov byte [rbx - 2], OP_LOAD_ATTR_INSTANCE_VALUE
.la_ic_inst_mt_spec_unlock:
    RT_UNLOCK ic_spec_lock
    jmp .la_simple_push

.la_ic_inst_mt_miss:
    cmp rdx, -2
    je .la_ic_inst_mt_err
    mov rdi, [rbp - LA_SAVE]
    call obj_decref
    jmp .la_simple_push
.la_ic_inst_mt_err:
    mov rdi, [rbp - LA_SAVE]
    call obj_decref
    jmp .la_propagate
.la_ic_inst_mt_unlock:
    OBJ_UNLOCK rdi
    jmp .la_simple_push
%endif

.la_simple_push:
    mov rax, [rbp - LA_ATTR]
    VPUSH rax

    ; DECREF obj
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi

    jmp .la_done

.la_method_load:
    ; flag=1: method-style load
    mov rax, [rbp - LA_ATTR]
    V_TEST_PTR rax, rcx
    ja .la_not_method              ; non-pointer can't be a method
    mov rcx, [rax + PyObject.ob_type]

    ; If attr is a bound method or method-wrapper (PyMethodObject layout),
    ; unwrap into [im_func, im_self] push pattern.
    lea rdx, [rel method_type]
    cmp rcx, rdx
    je .la_unwrap_bound_method
    extern method_wrapper_type
    lea rdx, [rel method_wrapper_type]
    cmp rcx, rdx
    je .la_unwrap_bound_method
    ; A bound builtin_function_or_method (func_self != 0) or PYWRAP is already
    ; complete and must NOT push LA_OBJ as an extra self argument.
    extern builtin_func_type
    lea rdx, [rel builtin_func_type]
    cmp rcx, rdx
    jne .la_not_bound_builtin
    cmp qword [rax + PyBuiltinObject.func_self], 0
    jne .la_not_method
.la_not_bound_builtin:

    ; Whether it binds is the object's question: a Python function always
    ; does, a builtin only when it is a method or wrapper descriptor rather
    ; than a module-level function.  Types and other callables never do.
    ;
    ; Only for an attribute that came from a TYPE DICT.  What a tp_getattr
    ; answers is built on the spot and never stamped -- a generator's `send`,
    ; a coroutine's, a file's -- so its func_kind says FUNCTION and this would
    ; decline it; the arms below already decide that case, by asking what kind
    ; of object the RECEIVER is.
    cmp qword [rbp - LA_FROM_TYPE], 0
    je .la_is_method_func
    mov rdi, rax
    xor esi, esi                   ; the receiver is decided further down
    extern builtin_should_bind
    call builtin_should_bind     ; err: no receiver given, nothing to refuse
    test eax, eax
    mov rax, [rbp - LA_ATTR]
    jnz .la_is_method_func
    jmp .la_not_method

.la_is_method_func:

    ; === IC: try to specialize as LOAD_ATTR_METHOD (203) ===
    ; Only when attr came from type dict (no tp_getattr path)
    cmp qword [rbp - LA_FROM_TYPE], 0
    jne .la_ic_check               ; from type dict → IC + method_push
    ; from_type=0: came from tp_getattr.  Most builtin types' tp_getattr hands
    ; back an unbound method that still needs self; the exceptions are the ones
    ; whose tp_getattr reads out of a namespace rather than off a type, where
    ; the answer is already a plain function.
    mov rdi, [rbp - LA_OBJ]
    V_TEST_PTR rdi, rax
    ja .la_method_push             ; non-ptr obj can't be heaptype
    mov rax, [rdi + PyObject.ob_type]
    ; If obj IS a type, the attribute is unbound → [NULL, func]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .la_not_method             ; class attribute → [NULL, func]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .la_not_method             ; heaptype instance attr → [NULL, func]
    ; Static types using instance_getattr (e.g. partial, _lru_cache_wrapper)
    ; already bound methods into PyMethodObject above; anything else returned
    ; came from the instance __dict__ and must not bind self.
    extern instance_getattr
    lea rcx, [rel instance_getattr]
    cmp [rax + PyTypeObject.tp_getattr], rcx
    je .la_not_method
    ; Module, function, descriptor wrappers, super, and bound methods answer
    ; from their own namespace rather than binding self.
    lea rcx, [rel module_type]
    cmp rax, rcx
    je .la_not_method
    lea rcx, [rel func_type]
    cmp rax, rcx
    je .la_not_method
    lea rcx, [rel classmethod_type]
    cmp rax, rcx
    je .la_not_method
    extern generic_alias_type
    lea rcx, [rel generic_alias_type]
    cmp rax, rcx
    je .la_not_method
    lea rcx, [rel staticmethod_type]
    cmp rax, rcx
    je .la_not_method
    extern super_type
    lea rcx, [rel super_type]
    cmp rax, rcx
    je .la_not_method
    lea rcx, [rel method_type]
    cmp rax, rcx
    je .la_not_method
    lea rcx, [rel method_wrapper_type]
    cmp rax, rcx
    je .la_not_method
    lea rcx, [rel builtin_func_type]
    cmp rax, rcx
    je .la_not_method
    jmp .la_method_push            ; built-in tp_getattr → [func, self]

.la_ic_check:
%ifdef NO_THREADED_IC
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .la_method_push
%endif

    ; Verify type has tp_dict with valid dk_version
    mov rdi, [rbp - LA_OBJ]        ; obj Value
    V_TEST_PTR rdi, rax
    ja .la_method_push             ; non-pointer obj, skip IC
    mov rcx, [rdi + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_dict]
    test rdx, rdx
    jz .la_method_push             ; no tp_dict, skip

    ; Write CACHE: [+0]=type version(32b), [+4]=dk_version(16b), [+6]=descr(64b)
    mov rax, [rcx + PyTypeObject.tp_flags]
    mov r8, rax
    shr rax, TYPE_VERSION_SHIFT
    test eax, eax
    jz .la_method_push             ; no version: not cacheable
    ; Dictless immutable static builtin type with no tp_getattr (dict, list,
    ; str, set, tuple, bytes, ...): single tp_version guard suffices and is
    ; lock-free in free-threaded mode (static tp_dict is immutable and builtin
    ; descriptors are immortal).  Monotonic single-shot CACHE under rt_threaded.
    test r8, TYPE_FLAG_HEAPTYPE | TYPE_FLAG_METATYPE
    jnz .la_ic_with_values
    cmp qword [rcx + PyTypeObject.tp_dictoffset], 0
    jne .la_ic_with_values
    cmp qword [rcx + PyTypeObject.tp_getattr], 0
    jne .la_ic_with_values
    extern ic_spec_lock
    RT_LOCK_GATED ic_spec_lock
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je .la_ic_nd_write
    cmp dword [rbx], 0
    jne .la_ic_nd_unlock           ; already published in MT: keep CACHE immutable
.la_ic_nd_write:
    mov [rbx], eax                 ; CACHE[+0] = type version
    mov rax, [rbp - LA_ATTR]
    mov [rbx + 6], rax             ; CACHE[+6] = descr (8 bytes unaligned)
    mov byte [rbx - 2], OP_LOAD_ATTR_METHOD_NO_DICT
.la_ic_nd_unlock:
    RT_UNLOCK_GATED ic_spec_lock
    jmp .la_method_push
.la_ic_with_values:
%ifdef NO_THREADED_IC
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .la_method_push
%else
    ; Verify tp_version is unchanged since pre-lookup snapshot so a concurrent
    ; type_setattr cannot pair a new version with a displaced descriptor.
    cmp rax, [rbp - LA_PRE_VER]
    jne .la_method_push
%endif
    extern ic_spec_lock
    RT_LOCK_GATED ic_spec_lock
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je .la_ic_wv_write
    cmp dword [rbx], 0
    jne .la_ic_wv_unlock           ; already published in MT: keep immutable
.la_ic_wv_write:
    mov [rbx], eax                 ; CACHE[+0] = type version
    mov rax, [rbp - LA_ATTR]
    mov [rbx + 6], rax             ; CACHE[+6] = descr (8 bytes unaligned)
    mov rdx, [rdx + PyDictObject.dk_version]
    mov word [rbx + 4], dx         ; CACHE[+4] = dk_version (low 16 bits)
    mov byte [rbx - 2], OP_LOAD_ATTR_METHOD_WITH_VALUES
.la_ic_wv_unlock:
    RT_UNLOCK_GATED ic_spec_lock

.la_method_push:
    ; It's a function -> method call pattern
    ; CPython order: push func (deeper), then self (TOS)
    ; Don't DECREF obj since it stays on stack as self
    mov rax, [rbp - LA_ATTR]
    VPUSH_PTR rax              ; push func (deeper slot = callable)
    mov rax, [rbp - LA_OBJ]
    VPUSH rax                  ; push self Value
    jmp .la_done

.la_unwrap_bound_method:
    ; Attr is a bound method from instance_getattr.
    ; Unwrap: push im_func (deeper), im_self (TOS).
    ; DECREF obj (not used — method has its own self ref).
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi

    mov rax, [rbp - LA_ATTR]    ; bound method
    ; INCREF im_func and im_self (we're creating new refs on the value stack)
    mov rdi, [rax + PyMethodObject.im_func]
    push rax
    push rax                    ; twice: rsp stays 16-byte aligned
    call obj_incref
    pop rax
    pop rax
    mov rdi, [rax + PyMethodObject.im_self]
    push rax
    push rax
    call obj_incref
    pop rax
    pop rax

    ; Push [im_func, im_self] then DECREF the method wrapper
    mov rcx, [rax + PyMethodObject.im_func]
    VPUSH_PTR rcx                    ; func (deeper)
    mov rcx, [rax + PyMethodObject.im_self]
    VPUSH_PTR rcx                    ; self (TOS)

    ; DECREF the method wrapper
    mov rdi, rax
    call obj_decref
    jmp .la_done

.la_not_method:
    ; Non-function attr with flag=1: push NULL then attr
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi
    VPUSH_NULL              ; push NULL
    mov rax, [rbp - LA_ATTR]
    VPUSH rax               ; push attr
    jmp .la_done

.la_handle_staticmethod:
    ; Unwrap: extract sm_callable from wrapper
    mov rdi, [rax + PyStaticMethodObject.sm_callable]
    push rdi                   ; save unwrapped func
    push rdi                   ; twice: rsp stays 16-byte aligned
    call obj_incref            ; INCREF unwrapped func

    ; DECREF wrapper
    mov rdi, [rbp - LA_ATTR]
    call obj_decref

    ; Update attr to unwrapped func
    pop rax
    pop rax
    mov [rbp - LA_ATTR], rax

    ; DECREF obj (not binding it as self)
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi

    cmp qword [rbp - LA_FLAG], 0
    jne .la_sm_flag1

    ; flag=0: push just the unwrapped func
    mov rax, [rbp - LA_ATTR]
    VPUSH_PTR rax
    jmp .la_done

.la_sm_flag1:
    ; flag=1: push NULL + func (no self binding)
    xor eax, eax
    VPUSH_NULL
    mov rax, [rbp - LA_ATTR]
    VPUSH_PTR rax
    jmp .la_done

.la_handle_property:
    ; A property found in the CLASS's own MRO is the property itself --
    ; `C.prop` is what `C.prop.__doc__ = ...` is written on, and dis.py opens
    ; with exactly that -- while one found on the METATYPE runs, which is what
    ; makes Enum.__members__ work.  type_getattr_meta reports which; deciding
    ; it here from "is the object a class" gets the second case wrong, which
    ; is why it went undone for so long.
    cmp qword [rbp - LA_OWNMRO], 0
    je .la_property_run
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi
    mov rax, [rbp - LA_ATTR]
    cmp qword [rbp - LA_FLAG], 0
    jne .la_prop_self_flag1
    VPUSH rax
    jmp .la_done
.la_prop_self_flag1:
    VPUSH_NULL
    VPUSH rax
    jmp .la_done

.la_property_run:
%ifdef NO_THREADED_IC
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .la_prop_call
%endif
    ; === IC: try to specialize as LOAD_ATTR_PROPERTY (242) ===
    ;
    ; This is where a @property is actually run, and until now it was the only
    ; place: every read of one took op_load_attr's whole prologue, the MRO
    ; lookup, the descriptor protocol, property_descr_get and then the generic
    ; call path for the getter.  Decomposing m_oo put the entire remaining gap
    ; there -- a method body reading one property cost 45.8ms against CPython's
    ; 34.8, where the same body reading a plain attribute cost 19.4 against
    ; 28.1.  Opcode 242 caches the getter and pushes its frame directly.
    ;
    ; Only flag=0 installs: a method-style load would have to push [NULL,
    ; value], and `obj.prop()` is not a shape worth a second cache layout.
    cmp qword [rbp - LA_FLAG], 0
    jne .la_prop_call
    mov rdi, [rbp - LA_OBJ]
    V_TEST_PTR rdi, rax
    ja .la_prop_call
    mov rax, [rdi + PyObject.ob_type]
    ; A __getattribute__ of the class's own runs instead of all of this.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN
    jnz .la_prop_call
    ; The version is what the handler guards on, and it is what pins the
    ; property the getter is read out of: rebinding the class attribute goes
    ; through type_setattr, which stamps a new one down every subclass.
    mov rcx, [rax + PyTypeObject.tp_flags]
    shr rcx, TYPE_VERSION_SHIFT
    test ecx, ecx
    jz .la_prop_call
    mov [rbp - LA_TAGTYPE], rax

    ; Ask the type by NAME rather than trusting LA_ATTR: what the handler will
    ; do on every later execution is resolve this name against this type, and
    ; this is the one place to check that the two agree.
    mov rdi, rax
    mov rsi, [rbp - LA_NAME]
    call type_lookup_cached        ; rax = owned Value (or 0)
    V_TEST_PTR rax, rdx
    ja .la_prop_call
    mov r8, rax
    cmp r8, [rbp - LA_ATTR]
    jne .la_prop_drop_call         ; a different answer: do not cache this one
    ; Exactly property, not a subclass of it: a subclass may define __get__.
    lea rcx, [rel property_type]
    cmp [r8 + PyObject.ob_type], rcx
    jne .la_prop_drop_call
    mov rax, [r8 + PyPropertyObject.prop_get]
    push rax
    sub rsp, 8
    mov rdi, r8
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .la_prop_call               ; no getter: the generic path raises
    jmp .la_prop_have_get
.la_prop_drop_call:
    mov rdi, r8
    call obj_decref
    jmp .la_prop_call
.la_prop_have_get:
    ; The getter has to be a shape the handler can run inline.  Checking it
    ; here as well as at every hit is what keeps a lambda with a default, a
    ; builtin or a generator from installing and deopting for ever.
    lea rcx, [rel func_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .la_prop_call
    mov rcx, [rax + PyFuncObject.func_code]
    cmp dword [rcx + PyCodeObject.co_argcount], 1
    jne .la_prop_call
    cmp dword [rcx + PyCodeObject.co_kwonlyargcount], 0
    jne .la_prop_call
    test dword [rcx + PyCodeObject.co_flags], \
         CO_VARARGS | CO_VARKEYWORDS | CO_GENERATOR | CO_COROUTINE | \
         CO_ASYNC_GENERATOR
    jnz .la_prop_call

    ; Install BEFORE the getter runs: the getter is arbitrary Python and may
    ; rewrite the very class this cached, and a version stamped after it would
    ; be the new one against a getter read before it.
    mov rcx, [rbp - LA_TAGTYPE]
    mov rcx, [rcx + PyTypeObject.tp_flags]
    shr rcx, TYPE_VERSION_SHIFT
    test ecx, ecx
    jz .la_prop_call
    cmp rcx, [rbp - LA_PRE_VER]
    jne .la_prop_call
    extern ic_spec_lock
    RT_LOCK_GATED ic_spec_lock
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je .la_prop_ic_write
    cmp dword [rbx], 0
    jne .la_prop_ic_unlock         ; already published in MT: keep immutable
.la_prop_ic_write:
    mov [rbx + 4], rax             ; CACHE[+4] = the getter
    mov dword [rbx], ecx           ; CACHE[+0] = the type's version
    mov byte [rbx - 2], OP_LOAD_ATTR_PROPERTY
.la_prop_ic_unlock:
    RT_UNLOCK_GATED ic_spec_lock

.la_prop_call:
    ; Call property_descr_get(property, obj)
    mov rdi, [rbp - LA_ATTR]   ; property descriptor
    mov rsi, [rbp - LA_OBJ]    ; obj Value
    call property_descr_get    ; err: 0 is offered to __getattr__ below
    ; A getter that raised an AttributeError has not failed -- it has said the
    ; attribute is absent, which is what __getattr__ is the hook for.  Asked
    ; here, before the object below is released.
    test rax, rax
    jnz .la_prop_got
    mov rdi, [rbp - LA_OBJ]
    mov rsi, [rbp - LA_NAME]
    extern attr_getattr_hook
    call attr_getattr_hook     ; -> rax = Value; 0 leaves it pending
.la_prop_got:
    mov [rbp - LA_SAVE], rax

    ; DECREF property wrapper
    mov rdi, [rbp - LA_ATTR]
    call obj_decref
    ; DECREF obj
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi

    mov rax, [rbp - LA_SAVE]
    ; A getter that raised hands back 0.
    test rax, rax
    jz .la_propagate
    ; Push result (property_descr_get already returns owned ref)
    cmp qword [rbp - LA_FLAG], 0
    jne .la_prop_flag1
    VPUSH rax
    jmp .la_done

.la_prop_flag1:
    ; flag=1: push NULL + result (it's a value, not a method)
    VPUSH_NULL
    VPUSH rax
    jmp .la_done

.la_handle_classmethod:
    ; Unwrap: extract cm_callable from wrapper
    mov rdi, [rax + PyClassMethodObject.cm_callable]
    push rdi                   ; save unwrapped func
    push rdi                   ; twice: rsp stays 16-byte aligned
    call obj_incref            ; INCREF unwrapped func

    ; DECREF wrapper
    mov rdi, [rbp - LA_ATTR]
    call obj_decref

    ; Update attr to unwrapped func
    pop rax
    pop rax
    mov [rbp - LA_ATTR], rax

    ; Determine class: if obj is a type, class=obj. Else class=type(obj).
    ; "obj is a type" is a flag on its metatype, not a comparison against the
    ; two we ship: a class built by a metaclass of its own is still a class,
    ; and asking the narrow question bound the metaclass instead.
    ; An immediate int or float has no ob_type to read: `(5).from_bytes`
    ; reaches a classmethod through one.
    mov rdi, [rbp - LA_OBJ]    ; obj Value
    V_TEST_PTR rdi, rax
    ja .la_cm_of_type
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .la_cm_obj_is_type
    jmp .la_cm_have_ob_type
.la_cm_of_type:
    mov rax, [rbp - LA_TAGTYPE]
.la_cm_have_ob_type:

    ; obj is an instance -> class = ob_type
    mov [rbp - LA_CLASS], rax  ; save class
    mov rdi, rax
    call obj_incref
    jmp .la_cm_have_class

.la_cm_obj_is_type:
    ; obj is a type -> class = obj itself
    mov [rbp - LA_CLASS], rdi  ; save class (= obj)
    call obj_incref

.la_cm_have_class:
    ; DECREF obj
    mov rdi, [rbp - LA_OBJ]
    DECREF_V_VM rdi, rsi

    cmp qword [rbp - LA_FLAG], 0
    jne .la_cm_flag1

    ; flag=0: create bound method(func, class) and push
    mov rdi, [rbp - LA_ATTR]   ; func
    mov rsi, [rbp - LA_CLASS]  ; class (as self)
    call method_new            ; INCREFs both func and class
    ; DECREF our refs to func and class
    push rax                   ; save method
    mov rdi, [rbp - LA_ATTR]
    call obj_decref
    mov rdi, [rbp - LA_CLASS]
    call obj_decref
    pop rax
    VPUSH_PTR rax
    jmp .la_done

.la_cm_flag1:
    ; flag=1: CPython order: push func (deeper), then class (TOS as self)
    mov rax, [rbp - LA_ATTR]   ; func
    VPUSH_PTR rax
    mov rax, [rbp - LA_CLASS]  ; class
    VPUSH_PTR rax
    jmp .la_done

.la_propagate:
    ; The exception is already pending; hand it to the frame's own handler.
    extern eval_exception_unwind
    leave
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.la_done:
    add rbx, 18            ; skip 9 CACHE entries
    leave
    DISPATCH
END_FUNC op_load_attr


;; ============================================================================
;; op_load_closure(ecx = slot, stack: -> cell) -> DISPATCH
;;
;; Same as LOAD_FAST -- loads the cell object itself (not its contents).
;; In Python 3.12, LOAD_CLOSURE is same opcode behavior as LOAD_FAST.
;; ============================================================================
DEF_FUNC_BARE op_load_closure
    mov rax, [r12 + PyFrame.localsplus + rcx*8]
    INCREF_V_VM rax, rdx
    VPUSH rax
    DISPATCH
END_FUNC op_load_closure

;; ============================================================================
;; op_load_deref(ecx = slot, stack: -> cell.ob_ref) -> DISPATCH
;;
;; Gets cell from localsplus[arg], then loads cell.ob_ref.
;; Raises NameError if cell is empty (ob_ref == NULL).
;; ============================================================================
DEF_FUNC_BARE op_load_deref
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]  ; rdi = cell object (payload)
    test rdi, rdi
    jz .deref_error
    OBJ_LOCK rdi
    mov rax, [rdi + PyCellObject.ob_ref]         ; rax = contained Value
    test rax, rax                                ; 0 means an empty cell
    jz .deref_unlock_error
    INCREF_V_VM rax, rdx
    OBJ_UNLOCK rdi
    VPUSH rax
    DISPATCH

.deref_unlock_error:
    OBJ_UNLOCK rdi
.deref_error:
    PUBLISH_FRAME
    mov edi, ecx
    call unbound_local_raise    ; does not return
END_FUNC op_load_deref

;; ============================================================================
;; op_load_fast_check(ecx = slot, stack: -> localsplus[slot]) -> DISPATCH
;;
;; Same as LOAD_FAST but raises UnboundLocalError if slot is NULL.
;; Used after DELETE_FAST and in exception handlers.
;; ============================================================================
DEF_FUNC_BARE op_load_fast_check
    mov rax, [r12 + PyFrame.localsplus + rcx*8]
    test rax, rax           ; an empty slot is 0
    jz .lfc_error
    INCREF_V_VM rax, rdx
    VPUSH rax
    DISPATCH

.lfc_error:
    PUBLISH_FRAME
    mov edi, ecx
    call unbound_local_raise    ; does not return
END_FUNC op_load_fast_check

;; ============================================================================
;; unbound_local_raise(edi = the localsplus slot) -> does not return
;;
;; "cannot access local variable 'x' where it is not associated with a value",
;; which is CPython's wording and names the variable.  The name is in the
;; frame's code object, at the same index the slot has.
;; ============================================================================
ULR_BUF   equ 264
ULR_FREE  equ 272           ; is this slot a free variable?
ULR_SLOT  equ 280
ULR_FRAME equ 288           ; + 0 pushes = 288
DEF_FUNC unbound_local_raise, ULR_FRAME
    mov [rbp - ULR_SLOT], rdi
    mov qword [rbp - ULR_FREE], 0

    ; CO_FAST_FREE in co_localspluskinds is what separates the two forms.
    mov rax, [r12 + PyFrame.code]
    test rax, rax
    jz .ulr_kind_done
    mov rax, [rax + PyCodeObject.co_localspluskinds]
    test rax, rax
    jz .ulr_kind_done
    mov rcx, [rbp - ULR_SLOT]
    cmp rcx, [rax + PyBytesObject.ob_size]
    jae .ulr_kind_done
    movzx edx, byte [rax + PyBytesObject.data + rcx]
    test edx, CO_FAST_FREE
    jz .ulr_kind_done
    mov qword [rbp - ULR_FREE], 1
.ulr_kind_done:

    mov r8, [rbp - ULR_SLOT]    ; the slot, across the appends
    lea rdi, [rbp - ULR_BUF]
    lea rsi, [rel ulr_open]
    cmp qword [rbp - ULR_FREE], 0
    je .ulr_have_open
    lea rsi, [rel ulr_free_open]
.ulr_have_open:
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax

    ; co_localsplusnames[slot], when the code object has one.
    mov rax, [r12 + PyFrame.code]
    test rax, rax
    jz .ulr_no_name
    mov rax, [rax + PyCodeObject.co_localsplusnames]
    test rax, rax
    jz .ulr_no_name
    movsxd rcx, r8d
    cmp rcx, [rax + PyTupleObject.ob_size]
    jae .ulr_no_name
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax + rcx*8]
    V_TEST_PTR rax, rdx
    ja .ulr_no_name
    test rax, rax
    jz .ulr_no_name
    lea rsi, [rax + PyStrObject.data]
    jmp .ulr_have_name
.ulr_no_name:
    lea rsi, [rel ulr_unknown]
.ulr_have_name:
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel ulr_close]
    cmp qword [rbp - ULR_FREE], 0
    je .ulr_have_close
    lea rsi, [rel ulr_free_close]
.ulr_have_close:
    call rbt_append_cstr

    extern exc_UnboundLocalError_type
    extern exc_NameError_type
    lea rdi, [rel exc_UnboundLocalError_type]
    cmp qword [rbp - ULR_FREE], 0
    je .ulr_raise
    lea rdi, [rel exc_NameError_type]
.ulr_raise:
    lea rsi, [rbp - ULR_BUF]
    extern raise_exception
    call raise_exception
    ud2
END_FUNC unbound_local_raise

section .rodata
lsa_bad_class_msg: db `super() argument 1 must be a type, not \x01`, 0
ulr_open:      db "cannot access local variable '", 0
ulr_close:     db "' where it is not associated with a value", 0
ulr_free_open: db "cannot access free variable '", 0
ulr_free_close: db "' where it is not associated with a value in enclosing scope", 0
ulr_unknown:   db "?", 0
section .text

;; ============================================================================
;; op_load_fast_and_clear(ecx = slot, stack: -> old_val) -> DISPATCH
;;
;; Used by comprehensions to save/restore iteration variable.
;; If slot is NULL, pushes NULL (no error).
;; ============================================================================
DEF_FUNC_BARE op_load_fast_and_clear
    mov rax, [r12 + PyFrame.localsplus + rcx*8]       ; may be empty (0)
    mov qword [r12 + PyFrame.localsplus + rcx*8], 0
    ; Ownership transfers to the stack, so no INCREF
    VPUSH rax
    DISPATCH
END_FUNC op_load_fast_and_clear

;; ============================================================================
;; op_load_super_attr - Load attribute via super()
;;
;; Opcode 141: LOAD_SUPER_ATTR
;; Stack: TOS=self, TOS1=class, TOS2=global_super
;; arg encoding: name_index = arg >> 2, method = arg & 1
;; Followed by 1 CACHE entry (2 bytes).
;;
;; Pops all three stack values, looks up attribute in class->tp_base->tp_dict
;; (walking the MRO chain), and pushes result.
;;
;; The low bit decides how MANY values come back, not just which: with it set
;; this is a method load and pushes two -- the callable and the receiver, or
;; NULL and a value that is not one -- and with it clear it pushes exactly
;; ONE, the attribute.  dis.stack_effect agrees: -1 with the bit, -2 without.
;; Pushing two either way is invisible in `return super().x`, where the extra
;; word dies with the frame, and becomes an extra argument the moment the
;; result is used in the middle of an expression.
;; ============================================================================
DEF_FUNC op_load_super_attr, LSA_FRAME
    PUBLISH_FRAME

    ; Save method flag and zero-arg/2-arg super flag
    mov eax, ecx
    and eax, 1
    mov [rbp - LSA_FLAG], rax
    mov eax, ecx
    and eax, 2
    mov [rbp - LSA_HAS2], rax

    ; Get name from co_names
    shr ecx, 2
    mov eax, ecx
    shl eax, 3                    ; payload array: 8-byte stride
    LOAD_CO_NAMES rsi
    mov rax, [rsi + rax]          ; name string
    mov [rbp - LSA_NAME], rax

    ; Pop self, class, global_super (all Values).
    VPOP rax                       ; self
    mov [rbp - LSA_SELF], rax
    VPOP rdi                       ; class
    mov [rbp - LSA_CLASS], rdi
    VPOP rax                       ; global_super
    extern eval_hook_mask
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR
    jnz .lsa_monitored
    DECREF_V_VM rax, rsi

    ; Argument 1 has to be a type: every walk below is over its MRO, and
    ; `super(1, self)` read a tp_mro off the number.  CPython checks this one
    ; FIRST, so `super(1, 5)` complains about the 1.  Whether it is a class is
    ; the metatype flag rather than a pointer compare, because a class built
    ; by a metaclass of its own has a metatype of its own.
    mov rdi, [rbp - LSA_CLASS]
    V_TEST_PTR rdi, rax
    ja .lsa_bad_class
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .lsa_bad_class

    ; super() searches the *instance's* MRO starting just past the class the
    ; method was defined in -- that is the whole point of it in a diamond,
    ; and following the defining class's own tp_base chain skipped the
    ; sibling branch entirely.
    ; The second argument is a VALUE and need not be a pointer at all, and
    ; type_is_subtype walks a tp_mro -- so asking it about the object read a
    ; field of an ordinary instance as an MRO tuple, and dereferenced an int
    ; or a float outright.  `super(C, 5).f` was a segfault, and so was
    ; CPython's own test_descr.test_proxy_super, which reaches here with a
    ; proxy object.
    extern type_is_subtype
    extern value_type
    mov rdi, [rbp - LSA_SELF]
    call value_type
    test rax, rax
    jz .lsa_origin_try_self
    mov [rbp - LSA_ORIGIN], rax     ; the instance's type, if it turns out to fit
    mov rdi, rax
    mov rsi, [rbp - LSA_CLASS]
    call type_is_subtype
    test eax, eax
    jz .lsa_origin_try_self
    mov rax, [rbp - LSA_ORIGIN]
    jmp .lsa_have_origin
.lsa_origin_try_self:
    ; A classmethod gets the class itself as the second argument.  Whether it
    ; IS a class is a flag on its type -- TYPE_FLAG_METATYPE is set on type,
    ; on both metatypes here and on any class deriving from type -- and not a
    ; pointer compare, because a class built by a metaclass of its own has a
    ; metatype of its own.
    mov rdi, [rbp - LSA_SELF]
    V_TEST_PTR rdi, rax
    ja .lsa_origin_class
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .lsa_origin_class
    mov rsi, [rbp - LSA_CLASS]
    call type_is_subtype
    test eax, eax
    jz .lsa_origin_class
    mov rax, [rbp - LSA_SELF]
    jmp .lsa_have_origin
.lsa_origin_class:
    ; Neither the object's type nor the object itself is a subtype of the
    ; class.  CPython's supercheck asks one more question before refusing --
    ; what the object says its class is -- and that is what makes super() work
    ; through a proxy that forwards attribute access, which is what
    ; test_descr.test_proxy_super is for.  The declared class is what CPython
    ; then searches and reports as __self_class__, and it arrives OWNED; every
    ; exit below would have to release it, so this shape is handed to the
    ; unspecialised path instead -- .lsa_via_object builds the real super
    ; object, whose constructor owns the declared class for as long as it
    ; lives.  Only a proxy ever reaches there.
    mov rdi, [rbp - LSA_SELF]
    IS_NONE rdi, rax
    je .lsa_unbound                 ; super(C, None) is CPython's UNBOUND super
    extern obj_declared_class
    call obj_declared_class
    ERR_PENDING .lsa_declared_raised
    test rax, rax
    jz .lsa_bad_self
    push rax
    push rax                        ; and a pad: the calls below stay aligned
    mov rdi, rax
    mov rsi, [rbp - LSA_CLASS]
    call type_is_subtype
    mov [rbp - LSA_ORIGIN], rax     ; the verdict, across the release
    pop rdi
    pop rdi
    call obj_decref                 ; obj_declared_class hands over a reference
    cmp qword [rbp - LSA_ORIGIN], 0
    je .lsa_bad_self
    jmp .lsa_via_object
.lsa_have_origin:
    mov [rbp - LSA_ORIGIN], rax

    ; The four names super answers for ITSELF.  This opcode has the three
    ; operands and no super object, so it searched the MRO for them and came
    ; back empty -- `super(list, [1]).__self__` was an AttributeError where
    ; CPython, whose unspecialised path builds a real super and getattrs it,
    ; answers the list.
    mov rdi, [rbp - LSA_NAME]
    mov rsi, [rbp - LSA_CLASS]
    mov rdx, [rbp - LSA_SELF]
    mov rcx, [rbp - LSA_ORIGIN]
    extern super_own_attr
    call super_own_attr
    test rax, rax
    jnz .lsa_own_attr

    ; The attribute form is super_lookup, which is also what a super OBJECT's
    ; tp_getattr calls -- the descriptor rules live in one place, and the two
    ; cannot answer differently.  The method form below keeps arms of its own,
    ; because it pushes two values and leaves a function unbound on purpose.
    cmp qword [rbp - LSA_FLAG], 0
    jne .lsa_method_walk
    mov rdi, [rbp - LSA_CLASS]
    mov rsi, [rbp - LSA_SELF]
    mov rdx, [rbp - LSA_ORIGIN]
    mov rcx, [rbp - LSA_NAME]
    lea r8, [rbp - LSA_BIND]        ; LSA_BIND is unused on this path
    extern super_lookup
    call super_lookup
    mov [rbp - LSA_ATTR], rax
    mov rdi, [rbp - LSA_CLASS]
    call obj_decref
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax
    mov rax, [rbp - LSA_ATTR]
    test rax, rax
    jz .lsa_attr_failed
    VPUSH rax
    jmp .lsa_done
.lsa_attr_failed:
    cmp qword [rbp - LSA_BIND], 0
    jne .lsa_absent                 ; nothing on the MRO has the name
    jmp .lsa_propagate              ; a property getter raised

.lsa_method_walk:
    mov rdi, [rbp - LSA_ORIGIN]
    mov rsi, [rbp - LSA_CLASS]
    extern type_mro_next
    call type_mro_next
    test rax, rax
    jz .lsa_not_found

.lsa_walk:
    ; rcx tracks the current type for .lsa_next_base, including when tp_dict is NULL.
    mov rcx, rax
    mov rdi, [rax + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .lsa_next_base

    push rax                       ; save current type
    push rax                       ; twice: rsp stays 16-byte aligned
    mov rsi, [rbp - LSA_NAME]      ; name
    call dict_get_mro
    pop rcx
    pop rcx                        ; restore current type
    test rax, rax
    jnz .lsa_found

.lsa_next_base:
    MRO_NEXT rcx, [rbp - LSA_ORIGIN]
    mov rax, rcx
    test rax, rax
    jnz .lsa_walk
    ; The MRO is exhausted: nothing after __thisclass__ defines the name.
    jmp .lsa_not_found

.lsa_unbound:
    ; CPython's unbound super: there is no instance, so nothing to search --
    ; but its own four names still answer, with __self__ and __self_class__
    ; both None.
    mov qword [rbp - LSA_ORIGIN], 0
    mov rdi, [rbp - LSA_NAME]
    mov rsi, [rbp - LSA_CLASS]
    mov rdx, [rbp - LSA_SELF]
    xor ecx, ecx
    call super_own_attr
    test rax, rax
    jnz .lsa_own_attr
    jmp .lsa_not_found

.lsa_via_object:
    ; A proxy: read the attribute off a real super object, which is the
    ; unspecialised path and is already right about the declared class.  The
    ; two operands stay held until the answer is in hand, so nothing here is
    ; owed if super_construct or a getter raises -- .lsa_propagate republishes
    ; the pre-pop stack top and lets the unwinder release them.
    mov rax, [rbp - LSA_CLASS]
    mov [rbp - LSA_ARGS], rax
    mov rax, [rbp - LSA_SELF]
    mov [rbp - LSA_ARGS + 8], rax
    extern super_construct
    extern super_type
    lea rdi, [rel super_type]
    lea rsi, [rbp - LSA_ARGS]
    mov edx, 2
    call super_construct
    test rax, rax
    jz .lsa_propagate
    mov [rbp - LSA_BIND], rax       ; the super object, owned
    jmp .lsa_via_getattr

.lsa_monitored:
    mov [rbp - LSA_SUPER], rax
    mov rdi, r12
    mov rsi, rbx
    mov rdx, rax
    mov rcx, [rbp - LSA_CLASS]
    mov r8, [rbp - LSA_SELF]
    mov r9, [rbp - LSA_HAS2]
    extern mon_load_super_obj
    call mon_load_super_obj     ; err: 0 checked below after DECREF
    mov [rbp - LSA_BIND], rax
    mov rdi, [rbp - LSA_SUPER]
    DECREF_V_VM rdi, rsi
    cmp qword [rbp - LSA_BIND], 0
    je .lsa_declared_raised
    jmp .lsa_via_getattr

.lsa_via_getattr:
    DUNDER_EXC_SAVE [rbp - LSA_SAVEDEXC]
    mov rdi, [rbp - LSA_BIND]
    mov rsi, [rbp - LSA_NAME]
    extern super_getattr_value
    call super_getattr_value
    mov [rbp - LSA_ATTR], rax
    mov rdi, [rbp - LSA_BIND]
    call obj_decref
    cmp qword [rbp - LSA_ATTR], 0
    jne .lsa_via_have
    ; A zero is either "nothing on the MRO has the name", which this words,
    ; or a property getter that raised, which is already pending.
    EXC_RAISED_SINCE [rbp - LSA_SAVEDEXC], rax, .lsa_declared_raised
    jmp .lsa_not_found

.lsa_via_have:
    mov rdi, [rbp - LSA_CLASS]
    call obj_decref
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax
    cmp qword [rbp - LSA_FLAG], 0
    je .lsa_via_one
    VPUSH_NULL                      ; a value, not a method: NULL beneath it
.lsa_via_one:
    mov rax, [rbp - LSA_ATTR]
    VPUSH rax
    jmp .lsa_done

.lsa_own_attr:
    ; One of super's own.  Release the operands, then push -- in method mode
    ; with a NULL beneath it, the way .lsa_prop_one does, because this is a
    ; value and not a method.
    mov [rbp - LSA_ATTR], rax
    mov rdi, [rbp - LSA_CLASS]
    call obj_decref
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax
    cmp qword [rbp - LSA_FLAG], 0
    je .lsa_own_one
    VPUSH_NULL
.lsa_own_one:
    mov rax, [rbp - LSA_ATTR]
    VPUSH rax
    jmp .lsa_done

.lsa_bad_class:
    ; Compose the message while the operands are still held, then release them
    ; and raise: the raise abandons this frame, so nothing may be owed by then.
    mov rdi, [rbp - LSA_CLASS]
    call value_type
    mov rsi, rax
    lea rdi, [rel lsa_bad_class_msg]
    extern type_name_message
    call type_name_message
    mov [rbp - LSA_ORIGIN], rax     ; the composed text, across the releases
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - LSA_CLASS]
    DECREF_V_VM rdi, rsi
    ; DISPATCH saved the stack top from before the three operands were popped.
    PUBLISH_SP_VM
    lea rdi, [rel exc_TypeError_type]
    mov rsi, [rbp - LSA_ORIGIN]
    extern raise_exception
    leave
    jmp raise_exception

.lsa_bad_self:
    ; Release what was popped and say what CPython says.
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - LSA_CLASS]
    call obj_decref
    ; DISPATCH saved the stack top from before the three operands were popped.
    PUBLISH_SP_VM
    RAISE exc_TypeError_type, "super(type, obj): obj must be an instance or subtype of type"

.lsa_declared_raised:
    ; A __class__ that raised.  The three operands are already off the stack
    ; and global_super is already released, so unwinding from DISPATCH's
    ; stack top -- which is what a jump out of obj_declared_class did --
    ; released all three again: three `super(C, proxy).x` with such a proxy
    ; freed super_type.  Release the two still held and say where the stack is.
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - LSA_CLASS]
    DECREF_V_VM rdi, rsi
    PUBLISH_SP_VM
    leave
    jmp eval_exception_unwind

.lsa_not_found:
    ; DECREF class and self
    mov rdi, [rbp - LSA_CLASS]
    call obj_decref
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax
.lsa_absent:
    ; CPython's wording names the attribute; ours said only "super: attribute
    ; not found", which is the same information minus the one part a reader
    ; needs.  The super OBJECT reaches the same sentence through the generic
    ; getattr path, which has a type to name.
    mov rdi, [rbp - LSA_NAME]
    extern super_no_attribute
    call super_no_attribute
    ; DISPATCH saved PyFrame.disp_sp prior to popping the three operands, and
    ; the unwinder cleans up from there -- republish r13 so they are not
    ; released a second time.
    PUBLISH_SP_VM
    leave
    jmp eval_exception_unwind

.lsa_found:
    ; rax = attribute Value (owned from dict_get_mro)
    mov [rbp - LSA_ATTR], rax

    ; DECREF class
    mov rdi, [rbp - LSA_CLASS]
    call obj_decref

    mov rax, [rbp - LSA_ATTR]

    ; A staticmethod reached through super() must be unwrapped and pushed
    ; unbound.  super().__new__(cls) supplies cls itself, so binding self here
    ; would call __new__(cls, cls, ...) — and a staticmethod wrapper has no
    ; tp_call, so it would raise "object is not callable" first.  LOAD_ATTR
    ; does the same thing at .la_handle_staticmethod.
    V_TEST_PTR rax, rcx
    ja .lsa_check_flag
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel staticmethod_type]
    cmp rcx, rdx
    je .lsa_staticmethod
    lea rdx, [rel classmethod_type]
    cmp rcx, rdx
    je .lsa_classmethod

.lsa_check_flag:
    ; Check method flag
    cmp qword [rbp - LSA_FLAG], 0
    je .lsa_attr_mode

    ; Method mode: CPython order: push func (deeper), then self (TOS) -- but
    ; only for something that BINDS, and only when super() is instance-bound.
    ; A class-bound super(C, cls) has LSA_SELF == LSA_ORIGIN (descriptor
    ; __get__(None, cls)), so a plain function stays unbound (e.g.
    ; IntEnum.__dict__['__new__'] accessed via super().__new__(cls, val)).
    mov [rbp - LSA_ATTR], rax
    V_TEST_PTR rax, rcx
    ja .lsa_method_unbound
    mov rcx, [rbp - LSA_SELF]
    cmp rcx, [rbp - LSA_ORIGIN]
    je .lsa_method_unbound
    mov rdi, rax
    xor esi, esi                   ; super() has already chosen the receiver
    call builtin_should_bind     ; err: no receiver given, nothing to refuse
    mov ecx, eax
    mov rax, [rbp - LSA_ATTR]
    test ecx, ecx
    jz .lsa_method_unbound
    VPUSH rax                      ; push func (deeper = callable)
    mov rax, [rbp - LSA_SELF]      ; self (already has ref from stack)
    VPUSH rax                      ; push self (TOS) -- a Value
    jmp .lsa_done

.lsa_method_unbound:
    ; NULL then the attribute, which is what a call with no receiver expects.
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rcx              ; self is not going on the stack
    VPUSH_NULL
    mov rax, [rbp - LSA_ATTR]
    VPUSH rax
    jmp .lsa_done

.lsa_attr_mode:
    ; Attr mode: super().meth is a *bound* method, exactly as it is in
    ; CPython -- the lookup goes through the descriptor protocol.  Pushing
    ; the raw function meant super().__init__(*args) called it with no self,
    ; so the first argument stood in for self and the real instance was
    ; never touched: a list subclass whose __init__ did super().__init__(*a)
    ; came out empty.  The non-star form works because the compiler emits
    ; method mode for it, which is why this went unnoticed.
    V_TEST_PTR rax, rcx
    ja .lsa_attr_plain
    ; A builtin method is equally a descriptor -- super().__init__ on a list
    ; subclass resolves to list.__init__, which is one of these -- but a
    ; module-level builtin parked in a class body is not, and super().f must
    ; hand that one over as it stands.
    mov [rbp - LSA_ATTR], rax
    mov rdi, rax
    xor esi, esi                   ; super() has already chosen the receiver
    extern builtin_should_bind
    call builtin_should_bind     ; err: no receiver given, nothing to refuse
    mov rax, [rbp - LSA_ATTR]
    test eax, eax
    jz .lsa_attr_plain

.lsa_attr_bind:
    mov [rbp - LSA_ATTR], rax
    mov rdi, rax
    mov rsi, [rbp - LSA_SELF]
    call method_new                ; INCREFs both
    mov [rbp - LSA_BIND], rax
    mov rdi, [rbp - LSA_ATTR]
    call obj_decref                ; release our ref on the function
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax              ; and on self
    mov rax, [rbp - LSA_BIND]
    VPUSH_PTR rax
    jmp .lsa_done

.lsa_attr_plain:
    ; Not a function.  A property still has to be RUN -- `super().value` is
    ; the getter's answer, not the descriptor -- and anything else is the
    ; class attribute itself.
    V_TEST_PTR rax, rcx
    ja .lsa_attr_value
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel property_type]
    cmp rcx, rdx
    je .lsa_attr_property
.lsa_attr_value:
    mov [rbp - LSA_ATTR], rax
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax
    mov rax, [rbp - LSA_ATTR]
    VPUSH rax                      ; push attr
    jmp .lsa_done

.lsa_attr_property:
    mov [rbp - LSA_ATTR], rax
    mov rdi, rax
    mov rsi, [rbp - LSA_SELF]
    call property_descr_get        ; -> rax = Value, owned  ; err: 0 goes to .lsa_propagate
    mov [rbp - LSA_BIND], rax
    mov rdi, [rbp - LSA_ATTR]
    call obj_decref
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax
    mov rax, [rbp - LSA_BIND]
    test rax, rax
    jz .lsa_propagate              ; the getter raised
    cmp qword [rbp - LSA_FLAG], 0
    je .lsa_prop_one
    VPUSH_NULL                     ; a value, not a method: NULL beneath it
.lsa_prop_one:
    VPUSH rax
    jmp .lsa_done

.lsa_propagate:
    ; As at .lsa_not_found: the unwinder starts from PyFrame.disp_sp, which is
    ; where the stack was before the three operands came off it.
    PUBLISH_SP_VM
    leave
    extern eval_exception_unwind
    jmp eval_exception_unwind

.lsa_staticmethod:
    ; Unwrap sm_callable, release the wrapper and self, push (NULL, callable)
    ; in both flag modes — a staticmethod never binds self.
    mov rcx, [rax + PyStaticMethodObject.sm_callable]
    mov [rbp - LSA_ATTR], rcx
    push rax                       ; save the wrapper
    mov rdi, rcx
    call obj_incref                ; we now own the callable
    pop rdi                        ; the wrapper
    call obj_decref
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax              ; not binding self
    cmp qword [rbp - LSA_FLAG], 0
    je .lsa_sm_one
    VPUSH_NULL
.lsa_sm_one:
    mov rax, [rbp - LSA_ATTR]
    VPUSH_PTR rax
    jmp .lsa_done

.lsa_classmethod:
    ; Unwrap cm_callable and bind it to the derived class, not to self:
    ; super().cm() must pass type(self), matching .la_handle_classmethod.
    mov rcx, [rax + PyClassMethodObject.cm_callable]
    mov [rbp - LSA_ATTR], rcx
    push rax                       ; save the wrapper
    mov rdi, rcx
    call obj_incref                ; we now own the callable
    pop rdi                        ; the wrapper
    call obj_decref

    ; class = self when self is already a type, else type(self).  self is a
    ; Value, so its type comes from value_type: `super(int, 1).from_bytes`
    ; read the immediate's low bits as an object header.
    mov rdi, [rbp - LSA_SELF]
    call value_type
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .lsa_cm_self_is_type
    mov [rbp - LSA_BIND], rax
    mov rdi, rax
    call obj_incref
    jmp .lsa_cm_have_class
.lsa_cm_self_is_type:
    mov rdi, [rbp - LSA_SELF]
    mov [rbp - LSA_BIND], rdi
    call obj_incref
.lsa_cm_have_class:
    mov rdi, [rbp - LSA_SELF]
    DECREF_V_VM rdi, rax              ; the class stands in for self

    cmp qword [rbp - LSA_FLAG], 0
    jne .lsa_cm_flag1

    ; Attr mode: one value, a method bound to the class
    mov rdi, [rbp - LSA_ATTR]
    mov rsi, [rbp - LSA_BIND]
    call method_new                ; INCREFs both
    push rax                       ; save the bound method
    mov rdi, [rbp - LSA_ATTR]
    call obj_decref
    mov rdi, [rbp - LSA_BIND]
    call obj_decref
    pop rax
    VPUSH_PTR rax
    jmp .lsa_done

.lsa_cm_flag1:
    ; Method mode: func deeper, the class as self on top
    mov rax, [rbp - LSA_ATTR]
    VPUSH_PTR rax
    mov rax, [rbp - LSA_BIND]
    VPUSH_PTR rax
    jmp .lsa_done

.lsa_done:
    ; Skip 1 CACHE entry = 2 bytes
    add rbx, 2
    leave
    DISPATCH
END_FUNC op_load_super_attr

;; ============================================================================
;; raise_name_not_defined(rdi = PyStrObject *name) -> does not return
;; Raise NameError with message "name 'X' is not defined"
;; rdi = name string object
;; Does not return.
;; ============================================================================
; The copy below is BOUNDED, and was not: a name long enough to fill the
; buffer wrote straight past the frame.  `if True: ` + `a` * 256 is a valid
; statement and its NameError carries a 256-character name, which overflowed a
; 256-byte buffer by the prefix, the suffix and the NUL -- and the crash landed
; in eval_return's DECREF of a frame field holding the bytes "efined".
; test_traceback's test_traceback_very_long_line is where it showed.
; 200 is CPython's own bound, not a buffer size: NAME_ERROR_MSG is
; "name '%.200s' is not defined", so a longer name is truncated there too and
; the messages match exactly.
RNND_BUF     equ 512
RNND_MAXNAME equ 200
RNND_FRAME   equ RNND_BUF
DEF_FUNC raise_name_not_defined, RNND_FRAME
    ; Build "name 'X' is not defined" in stack buffer
    lea rcx, [rbp - RNND_BUF]
    lea rsi, [rdi + PyStrObject.data]   ; name C-string

    ; "name '"
    mov dword [rcx], "name"
    mov word [rcx+4], " '"
    add rcx, 6

    ; Copy name
    mov edx, RNND_MAXNAME
.rnnd_copy:
    test edx, edx
    jz .rnnd_name_done
    mov al, [rsi]
    test al, al
    jz .rnnd_name_done
    mov [rcx], al
    inc rcx
    inc rsi
    dec edx
    jmp .rnnd_copy
.rnnd_name_done:

    ; "' is not defined"
    mov dword [rcx], "' is"
    mov dword [rcx+4], " not"
    mov dword [rcx+8], " def"
    mov dword [rcx+12], "ined"
    mov byte [rcx+16], 0
    ; Total appended: 16 chars

    extern exc_NameError_type
    lea rdi, [rel exc_NameError_type]
    lea rsi, [rbp - RNND_BUF]
    call raise_exception
END_FUNC raise_name_not_defined

;; ============================================================================
;; obj_getattr_opt(Value obj, PyStrObject *name) -> rax = Value, or 0
;;
;; One attribute lookup, with the descriptor protocol run over the result --
;; the same answer `obj.name` gives.  Returns 0 when there is no such
;; attribute; a getter that raises unwinds out of here the way it unwinds out
;; of any other call, so 0 never means "raised".
;;
;; Shared by getattr() and hasattr() so both execute the full descriptor
;; protocol (matching obj.name for properties, namedtuple descriptors, etc.).
;;
;; op_load_attr still has its own copy: it needs the unbound attribute and the
;; from-type flag to decide the two-slot push its method form uses, which a
;; function returning one value cannot give it.  tests/test_getattr_descriptors.py
;; pins the two to agree.
;; Fails: 0?
;; ============================================================================
GA_OBJ      equ 8
GA_NAME     equ 16
GA_ATTR     equ 24
GA_FROMTYPE equ 32
GA_CLASS    equ 40
GA_TYPE     equ 48
GA_SAVE     equ 56
GA_WALK     equ 64          ; the MRO cursor
GA_OWNMRO   equ 72          ; the attribute came from the CLASS's own MRO
GA_FROMMETA equ 80          ; type_getattr_meta's out-parameter
GA_FROMINST equ 88          ; instance_getattr_where's: instance storage
GA_FRAME    equ 104         ; + 1 push = 112 (16-aligned)
DEF_FUNC obj_getattr_raw, GA_FRAME
    push rbx
    mov [rbp - GA_OBJ], rdi
    mov [rbp - GA_NAME], rsi
    mov qword [rbp - GA_FROMTYPE], 0
    mov qword [rbp - GA_OWNMRO], 0
    mov qword [rbp - GA_FROMINST], 0

    ; The type to look in, and whether the object is a real pointer.
    V_TEST_PTR rdi, rax
    ja .ga_immediate
    test rdi, rdi
    jz .ga_none
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - GA_TYPE], rax
    jmp .ga_try_getattr

.ga_immediate:
    ; An int or a float immediate: its type is fixed by the tag.
    lea rax, [rel float_type]
    V_IS_INT rdi, rcx
    jb .ga_have_type
    lea rax, [rel int_type]
.ga_have_type:
    mov [rbp - GA_TYPE], rax
    ; fall through

.ga_try_getattr:
    ; tp_getattr resolves the whole thing when a type has one.  The immediate
    ; path reaches this too, which it did not before: int and float have a
    ; chain now, for .real and its three neighbours, and skipping it here made
    ; hasattr(5, "real") answer False while (5).real worked.  op_load_attr and
    ; this function are pinned to agree by tests/test_getattr_descriptors.py.
    mov rax, [rbp - GA_TYPE]
    mov rcx, [rax + PyTypeObject.tp_getattr]
    test rcx, rcx
    jz .ga_type_dict
    mov qword [rbp - GA_OWNMRO], 0
    mov rdi, [rbp - GA_OBJ]
    mov rsi, [rbp - GA_NAME]
    ; type_getattr can say WHICH MRO answered -- the class's own or its
    ; metatype's -- and the descriptor protocol below needs to know: a
    ; property found on the class is the property, one found on the metatype
    ; runs.  Nothing else has anything to report.
    extern type_getattr
    extern type_getattr_meta
    lea rdx, [rel type_getattr]
    cmp rcx, rdx
    je .ga_call_type_getattr
    ; The same question op_load_attr asks, and it has to get the same answer:
    ; tests/test_getattr_descriptors.py pins the two together.
    lea rdx, [rel instance_getattr]
    lea r10, [rel instance_getattr_where]
    cmp rcx, rdx
    je .ga_call_where
    lea rdx, [rel exc_getattr]
    cmp rcx, rdx
    jne .ga_call_getattr
    lea r10, [rel exc_getattr_where]
.ga_call_where:
    mov rdi, [rbp - GA_OBJ]
    mov rsi, [rbp - GA_NAME]
    lea rdx, [rbp - GA_FROMINST]
    xor ecx, ecx                ; getattr() wants the bound method itself
    call r10
    GETATTR_HOOK_SKIP .ga_where_answered
    ERR_PENDING .ga_return_zero
.ga_where_answered:
    test rax, rax
    jnz .ga_where_found
    ; As op_load_attr: an AttributeError installed on the way is the answer.
    ; getattr() and hasattr() see it pending and decide what it means.
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .ga_type_dict
    cmp qword [gs:ThreadState.current_exception], 0
    je .ga_type_dict
    xor eax, eax
    pop rbx
    leave
    ret
.ga_where_found:
    jmp .ga_getattr_done
.ga_call_type_getattr:
    mov qword [rbp - GA_FROMMETA], 0
    lea rdx, [rbp - GA_FROMMETA]
    call type_getattr_meta
    GETATTR_HOOK_SKIP .ga_tgm_ok
    ERR_PENDING .ga_return_zero
.ga_tgm_ok:
    test rax, rax
    jz .ga_type_dict
    cmp qword [rbp - GA_FROMMETA], 0
    jne .ga_getattr_done
    mov qword [rbp - GA_OWNMRO], 1
    jmp .ga_getattr_done
.ga_return_zero:
    xor eax, eax
    pop rbx
    leave
    ret
.ga_call_getattr:
    ; A MODULE's tp_getattr reads the module's own dict, which is INSTANCE
    ; storage: CPython's module_getattro hands the value back as it stands, so
    ; a staticmethod in a module dict is a staticmethod object and not the
    ; function inside it.  The descriptor block below ran over it and unwrapped
    ; it -- and lib/select.py keeps one there on purpose, because CPython's
    ; select.select is a C function that does NOT bind when a class body stores
    ; it, which is exactly what Lib/selectors.py does with it.
    lea rdx, [rel module_getattr]
    cmp rcx, rdx
    je .ga_getattr_as_is
    ; And a super's, as in op_load_attr: its answer is already final.
    lea rdx, [rel super_getattr_value]
    cmp rcx, rdx
    je .ga_getattr_as_is
    lea rdx, [rel generic_alias_getattr]
    cmp rcx, rdx
    je .ga_getattr_as_is
    lea rdx, [rel descr_func_attr]
    cmp rcx, rdx
    je .ga_getattr_as_is
    lea rdx, [rel property_getattr]
    cmp rcx, rdx
    jne .ga_getattr_go
.ga_getattr_as_is:
    mov qword [rbp - GA_FROMINST], 1
.ga_getattr_go:
    call rcx
    GETATTR_HOOK_SKIP .ga_ga_ok
    ERR_PENDING .ga_return_zero
.ga_ga_ok:
    test rax, rax
    jz .ga_type_dict
.ga_getattr_done:
    mov [rbp - GA_ATTR], rax
    jmp .ga_have_attr

.ga_none:
    xor eax, eax
    pop rbx
    leave
    ret

.ga_type_dict:
    ; Reset GA_FROMINST: tp_getattr missed, so anything found in the type's
    ; MRO dict IS a class attribute and must run the descriptor protocol.
    mov qword [rbp - GA_FROMINST], 0
    ; Walk the MRO, not just the exact type.  Stopping at the first tp_dict
    ; made everything object supplies invisible from an instance: `None.__new__`
    ; raised while `object.__new__` was fine, because only lookups on a TYPE
    ; walked.
    mov rax, [rbp - GA_TYPE]
    mov [rbp - GA_WALK], rax
.ga_mro_loop:
    mov rax, [rbp - GA_WALK]
    test rax, rax
    jz .ga_generic
    mov rax, [rax + PyTypeObject.tp_dict]
    test rax, rax
    jz .ga_mro_next
    mov rdi, rax
    mov rsi, [rbp - GA_NAME]
    call dict_get_mro
    test rax, rax
    jnz .ga_from_type
.ga_mro_next:
    mov rax, [rbp - GA_WALK]
    MRO_NEXT rax, [rbp - GA_TYPE]
    mov [rbp - GA_WALK], rax
    jmp .ga_mro_loop
.ga_from_type:
    mov [rbp - GA_ATTR], rax
    mov qword [rbp - GA_FROMTYPE], 1
    jmp .ga_have_attr

.ga_generic:
    ; The attributes every object has -- __class__, __dict__ -- which no
    ; individual tp_getattr provides.
    mov rdi, [rbp - GA_OBJ]
    mov rsi, [rbp - GA_NAME]
    call obj_generic_attr
    test rax, rax
    jz .ga_missing
    mov [rbp - GA_ATTR], rax

.ga_have_attr:
    ; --- the descriptor protocol, over whatever the lookup produced ---
    ; Except over INSTANCE STORAGE.  A property in an instance dict or a
    ; __slots__ slot is a property object, not a call to its getter.
    cmp qword [rbp - GA_FROMINST], 0
    jne .ga_plain
    mov rax, [rbp - GA_ATTR]
    V_TEST_PTR rax, rcx
    ja .ga_plain
    mov rcx, [rax + PyObject.ob_type]

    lea rdx, [rel staticmethod_type]
    cmp rcx, rdx
    je .ga_static

    lea rdx, [rel classmethod_type]
    cmp rcx, rdx
    je .ga_class

    lea rdx, [rel property_type]
    cmp rcx, rdx
    je .ga_property

    lea rdx, [rel getset_descr_type]
    cmp rcx, rdx
    je .ga_getset

    ; A user-defined descriptor: a heaptype whose own type defines __get__,
    ; or a static type that declares itself one (`super`).
    test dword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE | TYPE_FLAG_DESCRIPTOR
    jz .ga_plain
    mov rdi, rcx
    lea rsi, [rel dunder_get]
    call dunder_exists
    test eax, eax
    jz .ga_plain
    mov rdi, [rbp - GA_ATTR]
    ; Found in a CLASS's own MRO, it is read through the class: __get__(None,
    ; cls), as `cls.name` does.  Passing the class as the instance and its
    ; metatype as the owner made getattr(cls, name) disagree with cls.name for
    ; every Python-written data descriptor -- ctypes' Structure fields among
    ; them, whose __get__ then refused the class as "not a ctype instance".
    cmp qword [rbp - GA_OWNMRO], 0
    jne .ga_user_own
    mov rsi, [rbp - GA_OBJ]
    mov rdx, [rbp - GA_TYPE]
    jmp .ga_user_call
.ga_user_own:
    lea rsi, [rel none_singleton]
    mov rdx, [rbp - GA_OBJ]
.ga_user_call:
    lea rcx, [rel dunder_get]
    call dunder_call_3          ; err: 0 goes to the caller as it stands
    mov [rbp - GA_SAVE], rax
    mov rdi, [rbp - GA_ATTR]
    call obj_decref
    mov rax, [rbp - GA_SAVE]
    pop rbx
    leave
    ret

.ga_getset:
    ; As in op_load_attr: through the type it is a read, out of the type's own
    ; dict it is the descriptor itself.
    cmp qword [rbp - GA_FROMTYPE], 0
    je .ga_plain
    mov rdi, [rbp - GA_ATTR]
    mov rsi, [rbp - GA_OBJ]
    call getset_descr_get       ; err: 0 goes to the caller as it stands
    mov [rbp - GA_SAVE], rax
    mov rdi, [rbp - GA_ATTR]
    call obj_decref
    mov rax, [rbp - GA_SAVE]
    pop rbx
    leave
    ret

.ga_static:
    mov rax, [rbp - GA_ATTR]
    mov rbx, [rax + PyStaticMethodObject.sm_callable]
    INCREF rbx
    mov rdi, rax
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret

.ga_class:
    ; Bound to the class: to the object itself when that is already a type,
    ; and to its type otherwise.  An immediate int or float has no ob_type to
    ; read, and reaching for one dereferenced the number -- getattr(5,
    ; "from_bytes") is an ordinary thing to write.
    mov rax, [rbp - GA_ATTR]
    mov rbx, [rax + PyClassMethodObject.cm_callable]
    mov rdi, [rbp - GA_OBJ]
    V_TEST_PTR rdi, rcx
    ja .ga_class_of_type
    test rdi, rdi
    jz .ga_class_of_type
    mov rcx, [rdi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .ga_class_self
.ga_class_of_type:
    mov rdi, [rbp - GA_TYPE]
.ga_class_self:
    mov [rbp - GA_CLASS], rdi
    mov rdi, rbx
    mov rsi, [rbp - GA_CLASS]
    call method_new
    mov [rbp - GA_SAVE], rax
    mov rdi, [rbp - GA_ATTR]
    call obj_decref
    mov rax, [rbp - GA_SAVE]
    pop rbx
    leave
    ret

.ga_property:
    ; A property found in the CLASS's own MRO is the property itself --
    ; `C.prop` is what you write `C.prop.__doc__ = ...` on -- while one found
    ; on the METATYPE runs, which is what makes Enum.__members__ work.  Which
    ; it was is type_getattr_meta's answer; deciding it from "is the object a
    ; class" gets the second case wrong.
    cmp qword [rbp - GA_OWNMRO], 0
    je .ga_property_run
    mov rax, [rbp - GA_ATTR]
    pop rbx
    leave
    ret
.ga_property_run:
    mov rdi, [rbp - GA_ATTR]
    mov rsi, [rbp - GA_OBJ]
    call property_descr_get     ; err: 0 is offered to __getattr__ below
    ; As in op_load_attr: an AttributeError out of the getter is the attribute
    ; saying it is absent, and a class with __getattr__ gets its chance at the
    ; name.  getattr(o, n, default) reaches the property through here.
    test rax, rax
    jnz .ga_prop_got
    mov rdi, [rbp - GA_OBJ]
    mov rsi, [rbp - GA_NAME]
    call attr_getattr_hook
.ga_prop_got:
    mov [rbp - GA_SAVE], rax
    mov rdi, [rbp - GA_ATTR]
    call obj_decref
    mov rax, [rbp - GA_SAVE]
    pop rbx
    leave
    ret

.ga_plain:
    ; A function found on the type binds to the instance; one found on the
    ; instance does not.
    cmp qword [rbp - GA_FROMTYPE], 0
    je .ga_done
    mov rax, [rbp - GA_ATTR]
    V_TEST_PTR rax, rcx
    ja .ga_done
    mov rcx, [rax + PyObject.ob_type]
    cmp qword [rcx + PyTypeObject.tp_call], 0
    je .ga_done
    ; A type is callable but is not a method of its instance.
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .ga_done
    mov rdi, rax
    mov rsi, [rbp - GA_OBJ]
    call method_new
    mov [rbp - GA_SAVE], rax
    mov rdi, [rbp - GA_ATTR]
    call obj_decref
    mov rax, [rbp - GA_SAVE]
    pop rbx
    leave
    ret

.ga_done:
    mov rax, [rbp - GA_ATTR]
    pop rbx
    leave
    ret

.ga_missing:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC obj_getattr_raw

;; ============================================================================
;; obj_getattr_opt(rdi = obj, a Value, rsi = name) -> rax = the attribute,
;;   a Value and a new reference, or 0 with NOTHING pending when there is none
;;
;; CPython's PyObject_GetOptionalAttr: "no such attribute" is an answer, and
;; a __getattr__ hook gives it by raising AttributeError.  obj_getattr_raw
;; leaves that exception pending, with attr_error_pending saying what it is,
;; for the three callers that re-raise it under the hook's own wording --
;; getattr(), and print() reaching for write and flush.  Every other caller
;; asked a question whose answer may be no, carried on, and left the
;; exception behind for whatever looked at current_exception next:
;; `isinstance(m, C)` for a module with a PEP 562 hook ended the program with
;; a traceback for an AttributeError nothing had raised at it.
;;
;; The same exception can be pending behind an attribute that was FOUND.  A
;; module's tp_getattr asks its PEP 562 hook before the type's own attributes
;; are consulted, so for `__class__` the hook raises, the walk goes on to find
;; it on the type, and the answer arrives with the hook's AttributeError still
;; in the global -- which is what isinstance() asks of every object it is
;; handed.  So it is swallowed on both answers; rax is carried across in the
;; frame.
;; Fails: 0?
;; ============================================================================
GAO_VAL   equ 8
GAO_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC obj_getattr_opt, GAO_FRAME
    call obj_getattr_raw        ; err: swallows attr_error_pending and forwards non-attr errors
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .gao_out
    mov [rbp - GAO_VAL], rax
    call attr_miss_swallow
    mov rax, [rbp - GAO_VAL]
.gao_out:
    leave
    ret
END_FUNC obj_getattr_opt

;; ============================================================================
;; attr_miss_swallow() -> nothing
;;
;; After a lookup that answered 0 -- or that found the attribute somewhere
;; the hook was asked before: if what is pending is the AttributeError a
;; __getattr__ hook raised to say "absent" (attr_error_pending), release it.
;; Anything else pending is a real failure and is left alone.
;; ============================================================================
DEF_FUNC attr_miss_swallow
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .ams_done
    mov qword [gs:ThreadState.attr_error_pending], 0
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ams_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ams_done:
    leave
    ret
END_FUNC attr_miss_swallow

;; ============================================================================
;; The pure stack shuffles.  Nothing below reads a name or touches a dict.
;; ============================================================================

section .text

;; ============================================================================
;; op_pop_top(stack: val ->) -> DISPATCH - Pop, discard, DECREF TOS
;; ============================================================================
DEF_FUNC_BARE op_pop_top
    VPOP rax
    DECREF_V_LEAF rax, rdx
    DISPATCH
END_FUNC op_pop_top

;; ============================================================================
;; op_push_null(stack: -> NULL) -> DISPATCH - Push NULL (0) sentinel
;;
;; Used before LOAD_GLOBAL/LOAD_ATTR to mark callable slots.
;; ============================================================================
DEF_FUNC_BARE op_push_null
    VPUSH_NULL
    DISPATCH
END_FUNC op_push_null

;; ============================================================================
;; op_copy(ecx = pos, stack: -> copy of TOS[pos-1]) -> DISPATCH
;;
;; ecx = arg = position (1 = top of stack)
;; Stack layout: ... [r13 - N*8] ... [r13 - 8] [r13]
;;                                                ^ TOS (position 1)
;; ============================================================================
DEF_FUNC_BARE op_copy
    ; ecx = position (1-indexed from top)
    ; Compute address: r13 - ecx*8 (8 bytes/slot)
    mov rax, rcx
    mov rdx, r13
    shl rax, 3
    sub rdx, rax               ; slot i
    mov rax, [rdx]             ; peek the Value at position i
    INCREF_V_VM rax, rsi
    mov [r13], rax
    add r13, 8
    DISPATCH
END_FUNC op_copy

;; ============================================================================
;; op_swap(ecx = pos, stack: swap TOS and TOS[pos-1]) -> DISPATCH
;;
;; ecx = arg = position (1 = top, so swap(1) is a no-op, swap(2) swaps
;;   top two items, etc.)
;; TOS is at [r13-8], i-th item is at [r13 - i*8]
;; No reference count changes needed (just moving pointers).
;; ============================================================================
DEF_FUNC_BARE op_swap
    ; ecx = position (1-indexed from top)
    ; Swap TOS with the i-th item -- one word each now
    mov rax, rcx
    mov rdx, r13
    shl rax, 3
    sub rdx, rax               ; slot i
    mov r9, [rdx]
    mov r10, [r13 - 8]
    mov [rdx], r10
    mov [r13 - 8], r9
    DISPATCH
END_FUNC op_swap
