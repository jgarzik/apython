; func.asm - Functions, closures, and the cells they close over
;
; A cell is not a user-visible type; it exists only because a function
; needs somewhere to put a free variable, so it lives with the code that
; builds closures.
; Implements PyFuncObject: creation, calling, deallocation, and type descriptor

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern hash_not_implemented
extern dict_get
extern dict_set
extern dict_set_str
extern gc_alloc
extern gc_track
extern gc_dealloc
extern obj_decref
extern obj_incref
extern str_from_cstr
extern eval_frame
extern frame_new
extern frame_free
extern tuple_new
extern tuple_type
extern type_is_subtype
extern dict_type
extern code_type
extern type_type
extern exc_TypeError_type
extern exc_ValueError_type
extern rbt_append_cstr
extern set_exception

;; ============================================================================
;; func_new(PyCodeObject *code, PyObject *globals) -> PyFuncObject*
;; Allocate and initialize a new function object.
;; rdi = code object, rsi = globals dict
;; ============================================================================
DEF_FUNC func_new
    push rbx
    push r12
    push r13
    push r14                ; padding for 16-byte stack alignment

    mov rbx, rdi            ; rbx = code
    mov r12, rsi            ; r12 = globals

    ; Allocate PyFuncObject (GC-tracked)
    mov edi, PyFuncObject_size
    lea rsi, [rel func_type]
    call gc_alloc
    mov r13, rax            ; r13 = new func object (ob_ref_local=1, ob_tid and ob_type set)

    ; func_code = code; INCREF code
    mov [r13 + PyFuncObject.func_code], rbx
    INCREF rbx

    ; func_globals = globals; INCREF globals
    mov [r13 + PyFuncObject.func_globals], r12
    INCREF r12

    ; func_name = code->co_name; INCREF name
    mov rax, [rbx + PyCodeObject.co_name]
    mov [r13 + PyFuncObject.func_name], rax
    INCREF rax

    ; func_defaults = NULL
    mov qword [r13 + PyFuncObject.func_defaults], 0

    ; func_closure = NULL
    mov qword [r13 + PyFuncObject.func_closure], 0

    ; func_kwdefaults = NULL
    mov qword [r13 + PyFuncObject.func_kwdefaults], 0

    ; func_dict = NULL
    mov qword [r13 + PyFuncObject.func_dict], 0

    ; __qualname__ and __doc__ start empty and fall back to the code object;
    ; an assignment fills them in, and it must not land in func_dict.
    mov qword [r13 + PyFuncObject.func_qualname], 0
    mov qword [r13 + PyFuncObject.func_doc], 0
    ; No annotations until MAKE_FUNCTION hands some over.
    mov qword [r13 + PyFuncObject.func_annotations], 0
    mov qword [r13 + PyFuncObject.func_module], 0
    mov qword [r13 + PyFuncObject.func_type_params], 0
    mov qword [r13 + PyFuncObject.func_builtins], 0

    ; Resolve func_builtins (matching CPython's _PyEval_BuiltinsFromGlobals):
    ; globals['__builtins__'] (unwrapping a module to its __dict__), else the
    ; active frame's f_builtins, else builtins_dict_global.
    CSTRING rdi, "__builtins__"
    call str_from_cstr
    push rax
    sub rsp, 8
    mov rdi, r12
    mov rsi, rax
    extern dict_get_quiet
    call dict_get_quiet
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .fn_builtins_inherit
    V_TEST_PTR rax, rcx
    ja .fn_builtins_store
    extern module_type
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, module_type
    jne .fn_builtins_store
    mov rcx, [rax + PyModuleObject.mod_dict]
    test rcx, rcx
    jz .fn_builtins_store
    INCREF rcx
    push rcx
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rax
    jmp .fn_builtins_store
.fn_builtins_inherit:
    mov rax, [gs:ThreadState.eval_saved_r12]
    test rax, rax
    jz .fn_builtins_global
    mov rax, [rax + PyFrame.builtins]
    test rax, rax
    jnz .fn_builtins_incref
.fn_builtins_global:
    extern builtins_dict_global
    mov rax, [rel builtins_dict_global]
    test rax, rax
    jz .fn_builtins_done
.fn_builtins_incref:
    INCREF_V rax, rcx
.fn_builtins_store:
    mov [r13 + PyFuncObject.func_builtins], rax
.fn_builtins_done:
    ; Cache FRAME_NS_EXACT_DICTS once: func_globals and func_builtins are
    ; read-only after creation, so inline call handlers load this dword
    ; instead of chasing globals->ob_type and builtins->ob_type per call.
    xor ecx, ecx
    lea rdx, [rel dict_type]
    cmp [r12 + PyObject.ob_type], rdx
    jne .fn_ns_store
    mov rax, [r13 + PyFuncObject.func_builtins]
    test rax, rax
    jz .fn_ns_exact                     ; NULL falls back to exact builtins_dict_global
    V_TEST_PTR rax, rsi
    ja .fn_ns_store
    cmp [rax + PyObject.ob_type], rdx
    jne .fn_ns_store
.fn_ns_exact:
    mov ecx, FRAME_NS_EXACT_DICTS
.fn_ns_store:
    mov [r13 + PyFuncObject.func_ns_flags], ecx

    ; Snapshot globals['__name__'] into func_module (matching CPython's
    ; PyFunction_NewWithQualName) so later module renames do not alter __module__.
    lea rdi, [rel fn_dunder_name_key]
    call str_from_cstr
    push rax
    sub rsp, 8
    mov rdi, r12
    mov rsi, rax
    call dict_get_quiet
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    mov [r13 + PyFuncObject.func_module], rax

    mov rdi, r13
    call gc_track

    mov rax, r13            ; return func object
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC func_new

;; func_get_code(rdi = PyFuncObject*) -> rax = owned code object
DEF_FUNC_BARE func_get_code
    OBJ_LOCK rdi
    mov rax, [rdi + PyFuncObject.func_code]
    INCREF_OBJ rax, rcx
    OBJ_UNLOCK rdi
    ret
END_FUNC func_get_code

;; func_qualname_owned(rdi = PyFuncObject*) -> rax = owned name or 0
DEF_FUNC_BARE func_qualname_owned
    OBJ_LOCK rdi
    mov rax, [rdi + PyFuncObject.func_qualname]
    test rax, rax
    jnz .fqo_pin
    mov rcx, [rdi + PyFuncObject.func_code]
    mov rax, [rcx + PyCodeObject.co_qualname]
    test rax, rax
    jnz .fqo_pin
    mov rax, [rdi + PyFuncObject.func_name]
.fqo_pin:
    INCREF_V rax, rcx
    OBJ_UNLOCK rdi
    ret
END_FUNC func_qualname_owned

;; ============================================================================
;; func_call(PyFuncObject *callable, PyObject **args_ptr, int nargs) -> PyObject*
;; tp_call implementation for function objects.
;; rdi = function object, rsi = pointer to args array, edx = nargs
;;
;; r12 still holds the CALLER's frame pointer (callee-saved, set by eval loop,
;; preserved through op_call).
;;
;; Full argument binding following CPython initialize_locals:
;;   1. Create **kwargs dict if CO_VARKEYWORDS
;;   2. Copy positional args
;;   3. Handle *args (CO_VARARGS)
;;   4. Match keyword args (from kw_names_pending)
;;   5. Apply positional defaults (func_defaults)
;;   6. Apply kw-only defaults (func_kwdefaults)
;;
;; A call the binder refuses -- too many positionals, an unknown keyword, a
;; parameter left unfilled -- answers 0 with the TypeError pending, as a callee
;; that raised does.  The frame is freed by whichever refusal needed it to
;; word the message.
;; Fails: 0
;; ============================================================================
extern dict_new
extern str_data_cmp
extern cstr_data_cmp
extern ap_strcmp

DEF_FUNC func_call
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56             ; 48 bytes locals + 8 alignment
    ; Locals layout:
    ;   [rsp+0]  = kw_names_pending tuple (or NULL)
    ;   [rsp+8]  = positional_count
    ;   [rsp+16] = return value from eval_frame
    ;   [rsp+24] = kwargs_dict ptr (or NULL)
    ;   [rsp+32] = pinned kwdefaults dict (Phase 6)
    ;   [rsp+40] = *args slot index (Phase 3); Phase 6 loop index (dword),
    ;   [rsp+44] = Phase 6 loop end (dword)

    mov rbx, rdi            ; rbx = function object
    mov r14, rsi            ; r14 = args_ptr
    mov r15d, edx           ; r15d = nargs
    call func_get_code
    mov r13, rax            ; use one code snapshot throughout argument binding

    ; Read and clear kw_names_pending
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rsp+0], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    ; Compute positional_count = nargs - len(kw_names) or nargs if no kw
    mov ecx, r15d
    test rax, rax
    jz .no_kw_adjust
    mov rdx, [rax + PyTupleObject.ob_size]
    sub ecx, edx
.no_kw_adjust:
    mov [rsp+8], ecx        ; save positional_count
    mov qword [rsp+24], 0   ; kwargs_dict = NULL

    ; Check too many positional args (unless CO_VARARGS).
    ; When keyword arguments were also passed, defer this check until after
    ; Phase 4 (func_bind_kwargs) so unexpected/multiple/posonly keyword errors
    ; take precedence, matching CPython.
    mov eax, [r13 + PyCodeObject.co_argcount]
    cmp ecx, eax
    jbe .args_count_ok
    mov edx, [r13 + PyCodeObject.co_flags]
    test edx, CO_VARARGS
    jnz .args_count_ok
    cmp qword [rsp+0], 0
    jne .general_binder
    ; Too many positional args — raise TypeError with CPython-format message
    ; ecx = given positional count, rbx = func
    mov esi, ecx               ; esi = nargs_given
    xor edx, edx               ; edx = kwonly_given (0 when no kwargs)
    mov rdi, rbx               ; rdi = func
    mov rcx, r13               ; code snapshot
    call set_too_many_positional
    jmp .fc_refused
.args_count_ok:

    ; === The shape almost every call has ===
    ; N positional arguments, exactly filling N parameters: no keywords, no
    ; *args, no **kwargs, no keyword-only parameters.  The six binder phases
    ; below reduce to the copy loop. Every positional slot will be filled.
    ;
    ; Defaults need no test.  Every parameter has an argument, so a default
    ; could not apply to one.
    ;
    ; r13 = func_code, eax = co_argcount, ecx = positional_count.
    cmp qword [rsp+0], 0
    jne .general_binder                 ; keywords were passed
    cmp ecx, eax
    jne .general_binder                 ; not an exact fill
    cmp dword [r13 + PyCodeObject.co_kwonlyargcount], 0
    jne .general_binder
    test dword [r13 + PyCodeObject.co_flags], CO_VARARGS | CO_VARKEYWORDS
    jnz .general_binder

    mov rdx, [rbx + PyFuncObject.func_builtins]
    test rdx, rdx
    jnz .fast_have_builtins
    mov rdx, [rel builtins_dict_global]
.fast_have_builtins:
    mov rsi, [rbx + PyFuncObject.func_globals]
    xor ecx, ecx
    mov rdi, r13
    call frame_new
    mov r12, rax
    mov [r12 + PyFrame.func_obj], rbx

    mov ecx, r15d                       ; nargs, and every parameter's argument
    test ecx, ecx
    jz .args_valid
    xor eax, eax
.fast_bind:
    mov r8, rax
    shl r8, 3                           ; localsplus at 8-byte stride
    mov rdx, [r14 + r8]
    INCREF_V rdx, r9
    mov [r12 + PyFrame.localsplus + r8], rdx
    inc eax
    cmp eax, ecx
    jb .fast_bind
    jmp .args_valid

.general_binder:
    mov rdx, [rbx + PyFuncObject.func_builtins]
    test rdx, rdx
    jnz .gen_have_builtins
    mov rdx, [rel builtins_dict_global]
.gen_have_builtins:

    ; Create new frame: frame_new(code, globals, builtins, locals=NULL)
    mov rdi, r13
    mov rsi, [rbx + PyFuncObject.func_globals]
    xor ecx, ecx
    call frame_new
    mov r12, rax            ; r12 = new frame

    ; Store function object in frame for COPY_FREE_VARS
    mov [r12 + PyFrame.func_obj], rbx

    ; === Phase 1: Create **kwargs dict if CO_VARKEYWORDS ===
    mov ecx, [r13 + PyCodeObject.co_flags]
    test ecx, CO_VARKEYWORDS
    jz .no_kwargs_dict

    call dict_new
    mov [rsp+24], rax       ; save kwargs_dict

    ; Place kwargs dict at localsplus[co_argcount + co_kwonlyargcount + varargs_offset]
    mov ecx, [r13 + PyCodeObject.co_argcount]
    add ecx, [r13 + PyCodeObject.co_kwonlyargcount]
    mov edx, [r13 + PyCodeObject.co_flags]
    test edx, CO_VARARGS
    jz .no_varargs_offset
    inc ecx
.no_varargs_offset:
    movsxd rcx, ecx
    mov rdx, rcx
    shl rcx, 3                 ; localsplus 8 bytes/slot
    mov [r12 + PyFrame.localsplus + rcx], rax   ; a dict pointer is its own Value

.no_kwargs_dict:
    ; === Phase 2: Copy positional args ===
    mov eax, [r13 + PyCodeObject.co_argcount]
    mov ecx, [rsp+8]       ; positional_count
    cmp ecx, eax
    cmovb eax, ecx         ; min(positional_count, co_argcount)
    xor ecx, ecx
    test eax, eax
    jz .positional_done
    mov r10d, eax                  ; r10d = loop limit (preserved across loop)

.bind_positional:
    mov r8, rcx
    mov r11, rcx
    shl r8, 3                      ; localsplus at 8-byte stride
    mov rdx, [r14 + r8]            ; the argument Value
    INCREF_V rdx, r9
    mov [r12 + PyFrame.localsplus + r8], rdx
    inc ecx
    cmp ecx, r10d
    jb .bind_positional

.positional_done:
    ; === Phase 3: Handle *args (CO_VARARGS) ===
    mov eax, [r13 + PyCodeObject.co_argcount]
    mov ecx, [r13 + PyCodeObject.co_flags]
    test ecx, CO_VARARGS
    jz .varargs_done

    ; *args slot = co_argcount + co_kwonlyargcount
    ; (localsplus layout: [positional] [kw-only] [*args] [**kwargs])
    mov ecx, [r13 + PyCodeObject.co_kwonlyargcount]
    add eax, ecx             ; eax = slot index for *args

    ; excess = positional_count - co_argcount
    mov ecx, [rsp+8]         ; positional_count
    sub ecx, [r13 + PyCodeObject.co_argcount]
    jle .empty_varargs

    push rax
    movsx rdi, ecx
    push rdi
    call tuple_new
    pop rcx                   ; rcx = excess count
    pop rdx                   ; rdx = *args slot index

    ; Fill tuple: copy excess positional args
    mov r8d, [r13 + PyCodeObject.co_argcount] ; source start index
    xor esi, esi
.fill_varargs:
    cmp esi, ecx
    jge .store_varargs
    lea edi, [r8d + esi]
    movsxd rdi, edi
    mov r10, rdi
    shl r10, 3                      ; one Value per argument slot
    mov r9, [r14 + r10]             ; the argument Value
    mov r10, [rax + PyTupleObject.ob_item]
    INCREF_V r9, r11
    mov [r10 + rsi * 8], r9
    inc esi
    jmp .fill_varargs

.store_varargs:
    mov r11, rdx
    shl rdx, 3                 ; localsplus 8 bytes/slot
    mov [r12 + PyFrame.localsplus + rdx], rax   ; a tuple pointer is its own Value
    jmp .varargs_done

.empty_varargs:
    mov [rsp+40], rax           ; save slot index
    xor edi, edi
    call tuple_new
    mov rdx, [rsp+40]           ; rdx = slot index
    mov r11, rdx
    shl rdx, 3                 ; localsplus 8 bytes/slot
    mov [r12 + PyFrame.localsplus + rdx], rax   ; a tuple pointer is its own Value

.varargs_done:
    ; === Phase 4: Match keyword args ===
    mov rax, [rsp+0]       ; kw_names_pending
    test rax, rax
    jz .kw_done

    ; Call helper: func_bind_kwargs(func, frame, args, positional_count, kw_names, kwargs_dict)
    mov rdi, rbx            ; function object
    mov rsi, r12            ; frame
    mov rdx, r14            ; args_ptr
    mov ecx, [rsp+8]        ; positional_count
    mov r8, rax              ; kw_names tuple
    mov r9, [rsp+24]         ; kwargs_dict (NULL if no CO_VARKEYWORDS)
    call func_bind_kwargs
    ERR_NULL .fc_refused     ; the frame went with the refusal

    ; Deferred too-many-positional check (after keyword validation succeeded).
    mov eax, [r13 + PyCodeObject.co_argcount]
    mov ecx, [rsp+8]
    cmp ecx, eax
    jbe .kw_done
    test dword [r13 + PyCodeObject.co_flags], CO_VARARGS
    jnz .kw_done
    ; Count keyword-only arguments filled in localsplus[co_argcount .. +co_kwonlyargcount)
    xor edx, edx
    mov r8d, [r13 + PyCodeObject.co_kwonlyargcount]
    test r8d, r8d
    jz .kw_too_many_go
    movsxd r9, eax
    movsxd r10, r8d
    add r10, r9
.kw_cnt_kwo:
    cmp r9, r10
    jge .kw_too_many_go
    cmp qword [r12 + PyFrame.localsplus + r9*8], 0
    je .kw_cnt_next
    inc edx
.kw_cnt_next:
    inc r9
    jmp .kw_cnt_kwo
.kw_too_many_go:
    push rdx
    push rdx
    mov rdi, r12
    call frame_free
    pop rdx
    pop rdx
    mov rdi, rbx
    mov esi, [rsp+8]
    mov rcx, r13               ; code snapshot
    call set_too_many_positional
    jmp .fc_refused

.kw_done:
    ; === Phase 5: Apply positional defaults ===
    cmp qword [rbx + PyFuncObject.func_defaults], 0
    je .pos_defaults_done
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_defaults]
    test rax, rax
    jz .pos_defaults_unlock_done
    INCREF rax
    OBJ_UNLOCK rbx
    mov r11d, [rsp+8]       ; positional_count (read before pinning tuple)
    push rax                ; pin defaults tuple across Phase 5 (and pad)
    push rax

    mov edx, [r13 + PyCodeObject.co_argcount]

    ; If all positional slots already filled, skip
    cmp r11d, edx
    jge .pos_defaults_drop

    ; defcount = len(defaults)
    mov rcx, [rax + PyTupleObject.ob_size]
    ; m = co_argcount - defcount
    mov esi, edx
    sub rsi, rcx

    ; Fill localsplus[i] for unfilled slots with defaults
    xor edi, edi            ; i = 0 (check all positional slots)
.defaults_loop:
    cmp edi, edx
    jge .pos_defaults_drop

    mov r10, rdi
    cmp qword [r12 + PyFrame.localsplus + r10*8], 0
    jne .defaults_next

    ; Must have a default (i >= m)
    movsxd r8, edi
    cmp r8, rsi
    jl .defaults_next

    ; defaults[i - m]
    mov r8, rdi
    sub r8, rsi
    mov r9, [rax + PyTupleObject.ob_item]       ; Values
    mov r9, [r9 + r8*8]                          ; Value
    movsxd r8, edi
    mov r11, r8
    shl r8, 3                  ; localsplus 8 bytes/slot
    INCREF_V r9, r10
    mov [r12 + PyFrame.localsplus + r8], r9

.defaults_next:
    inc edi
    jmp .defaults_loop

.pos_defaults_unlock_done:
    OBJ_UNLOCK rbx
    jmp .pos_defaults_done
.pos_defaults_drop:
    pop rdi
    pop rax
    call obj_decref

.pos_defaults_done:
    ; === Phase 6: Apply kw-only defaults ===
    cmp qword [rbx + PyFuncObject.func_kwdefaults], 0
    je .kw_defaults_done
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_kwdefaults]
    test rax, rax
    jz .kw_defaults_unlock_done
    INCREF rax
    OBJ_UNLOCK rbx
    mov [rsp+32], rax       ; pin kwdefaults dict across Phase 6

    mov ecx, [r13 + PyCodeObject.co_argcount]       ; ecx = co_argcount
    mov edx, [r13 + PyCodeObject.co_kwonlyargcount] ; edx = co_kwonlyargcount
    test edx, edx
    jz .kw_defaults_drop

    ; For i in [co_argcount..co_argcount+co_kwonlyargcount):
    ;   if localsplus[i] is NULL: look up name in kwdefaults dict
    mov esi, ecx            ; esi = i = co_argcount
    add edx, ecx            ; edx = co_argcount + co_kwonlyargcount (end)

.kw_defaults_loop:
    cmp esi, edx
    jge .kw_defaults_drop

    movsxd r8, esi
    cmp qword [r12 + PyFrame.localsplus + r8*8], 0
    jne .kw_defaults_next

    ; Slot is NULL - look up param name in kwdefaults dict
    mov [rsp+40], esi
    mov [rsp+44], edx

    mov rdi, [r13 + PyCodeObject.co_localsplusnames]
    mov r8, [rdi + PyTupleObject.ob_item]            ; payloads
    movsxd r9, esi
    mov rsi, [r8 + r9*8]                              ; param name string

    ; dict_get(kwdefaults, param_name) -> owned Value or NULL
    mov rdi, rax            ; kwdefaults dict
    call dict_get       ; err: tested at .kw_default_miss, once the loop registers are back

    mov r8, rax             ; r8 = value Value (or NULL)
    mov esi, [rsp+40]
    mov edx, [rsp+44]
    mov rax, [rsp+32]       ; rax = kwdefaults dict

    test r8, r8
    jz .kw_default_miss     ; not in kwdefaults, skip (would be error)

    ; Assign (already owned from dict_get)
    movsxd r9, esi
    mov r11, r9
    shl r9, 3                  ; localsplus 8 bytes/slot
    mov [r12 + PyFrame.localsplus + r9], r8

.kw_defaults_next:
    inc esi
    jmp .kw_defaults_loop

.kw_defaults_unlock_done:
    OBJ_UNLOCK rbx
    jmp .kw_defaults_done
.kw_defaults_drop:
    mov rdi, [rsp+32]
    call obj_decref

.kw_defaults_done:
    ; === Phase 6.5: Validate all required args are filled ===
    mov ecx, [r13 + PyCodeObject.co_argcount]
    add ecx, [r13 + PyCodeObject.co_kwonlyargcount]
    test ecx, ecx
    jz .args_valid
    xor esi, esi
.check_args_loop:
    cmp esi, ecx
    jge .args_valid
    movsxd r8, esi
    cmp qword [r12 + PyFrame.localsplus + r8*8], 0
    je .args_missing
    inc esi
    jmp .check_args_loop
.args_missing:
    ; The names of what is missing come out of the frame's empty slots, so
    ; the refusal frees the frame rather than the caller.
    mov rdi, rbx
    mov rsi, r12
    extern set_missing_arguments
    call set_missing_arguments
    jmp .fc_refused
.args_valid:
    ; === Phase 7: Call eval_frame ===
    mov rdi, r12
    call eval_frame
    ; eval_frame returns a packed Value and func_call returns a packed Value;
    ; preserve rax directly across frame_free with no unpacking.
    mov [rsp+16], rax       ; park the return Value across frame_free

    ; Free the frame (unless generator owns it: instr_ptr != 0)
    cmp qword [r12 + PyFrame.instr_ptr], 0
    jne .skip_frame_free
    mov rdi, r12
    call frame_free
.skip_frame_free:

.fc_out:
    DECREF_OBJ r13, rcx
    mov rax, [rsp+16]       ; the return Value
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fc_refused:
    ; The binder already freed any partially filled frame.
    mov qword [rsp+16], 0
    jmp .fc_out
.kw_default_miss:
    ; Absent -- or __kwdefaults__, which is an ordinary dict, could not be
    ; searched.  The frame goes back as it does for any other refusal.
    cmp qword [gs:ThreadState.current_exception], 0
    je .kw_defaults_next
    mov rdi, [rsp+32]       ; drop pinned kwdefaults dict
    call obj_decref
    mov rdi, r12
    call frame_free
    jmp .fc_refused
END_FUNC func_call

;; ============================================================================
;; func_bind_kwargs - Bind keyword arguments to frame locals
;;
;; rdi = function object
;; rsi = frame
;; rdx = args_ptr
;; ecx = positional_count
;; r8  = kw_names tuple (NOT NULL)
;; r9  = kwargs_dict (or NULL if no CO_VARKEYWORDS)
;;   -> rax = 1, or 0 with the TypeError pending and the FRAME FREED: an
;;      unexpected keyword's message is worded from it
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL func_bind_kwargs
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56             ; 48 bytes locals + 8 alignment (5 pushes + 56 = 96)
    ; Locals:
    ;   [rsp+0]  = kwargs_dict (or NULL)
    ;   [rsp+8]  = kw_count
    ;   [rsp+16] = kw_index
    ;   [rsp+24] = kw_names->ob_item
    ;   [rsp+32] = co_localsplusnames->ob_item
    ;   [rsp+40] = co_posonlyargcount (dword)
    ;   [rsp+44] = co_argcount + co_kwonlyargcount (dword)

    mov rbx, rdi            ; function object
    mov r12, rsi            ; frame
    mov r13, rdx            ; args_ptr
    mov r14, r8             ; kw_names tuple
    mov r15d, ecx           ; positional_count

    mov [rsp+0], r9         ; kwargs_dict

    mov rax, [r14 + PyTupleObject.ob_size]
    mov [rsp+8], rax        ; kw_count
    mov qword [rsp+16], 0   ; kw_index = 0

    mov r11, [r14 + PyTupleObject.ob_item]
    mov [rsp+24], r11
    mov rdi, [r12 + PyFrame.code]
    mov r8, [rdi + PyCodeObject.co_localsplusnames]
    mov r8, [r8 + PyTupleObject.ob_item]
    mov [rsp+32], r8
    mov r9d, [rdi + PyCodeObject.co_posonlyargcount]
    mov [rsp+40], r9d
    mov r10d, [rdi + PyCodeObject.co_argcount]
    add r10d, [rdi + PyCodeObject.co_kwonlyargcount]
    mov [rsp+44], r10d

.kw_outer:
    mov rcx, [rsp+16]
    cmp rcx, [rsp+8]
    jge .kw_outer_done

    ; kw_name = kw_names[kw_index]
    mov rsi, [r11 + rcx*8]
    mov edx, r9d            ; j = co_posonlyargcount

.kw_inner:
    cmp edx, r10d
    jge .kw_not_found

    mov rax, [r8 + rdx*8]

    ; Fast path: pointer equality (interned strings)
    cmp rax, rsi
    je .kw_found

    ; Slow path: compare string content (check lengths first)
    mov rdi, [rax + PyStrObject.ob_size]
    cmp rdi, [rsi + PyStrObject.ob_size]
    jne .kw_inner_next

    ; Compare string data (both null-terminated)
    push rdx
    push rsi
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rsi + PyStrObject.data]
    call ap_strcmp
    pop rsi
    pop rdx
    mov r11, [rsp+24]
    mov r8, [rsp+32]
    mov r9d, [rsp+40]
    mov r10d, [rsp+44]

    test eax, eax
    jz .kw_found

.kw_inner_next:
    inc edx
    jmp .kw_inner

.kw_found:
    ; rdx = j (param index in localsplus; zero-extended by edx ops)
    ; Check if slot already filled ("multiple values for argument")
    cmp qword [r12 + PyFrame.localsplus + rdx*8], 0
    jne .kw_multiple

    ; Assign: localsplus[j] = args[positional_count + kw_index], INCREF
    mov rcx, [rsp+16]
    add ecx, r15d
    mov rdi, [r13 + rcx*8]    ; the argument Value
    INCREF_V rdi, rax
    mov [r12 + PyFrame.localsplus + rdx*8], rdi
    inc qword [rsp+16]
    jmp .kw_outer

.kw_not_found:
    ; Add to **kwargs if available
    mov rdi, [rsp+0]
    test rdi, rdi
    jz .kw_unexpected       ; no **kwargs, raise TypeError

    ; dict_set(kwargs_dict, key Value, value Value)
    mov rcx, [rsp+16]
    add ecx, r15d
    mov rdx, [r13 + rcx*8]         ; the value Value (rsi already holds kw_name)
    call dict_set
    ERR_M1 .kw_set_raised
    mov r11, [rsp+24]
    mov r8, [rsp+32]
    mov r9d, [rsp+40]
    mov r10d, [rsp+44]
    inc qword [rsp+16]
    jmp .kw_outer

.kw_multiple:
    ; "h() got multiple values for argument 'x'"; frees the frame
    mov rax, [rsp+16]
    mov rdx, [r11 + rax*8]         ; the keyword's name
    mov rdi, rbx
    mov rsi, r12
    extern set_multiple_values
    call set_multiple_values       ; rax = 0
    jmp .kw_out

.kw_unexpected:
    ; "h() got some positional-only..." or "got an unexpected keyword..."; frees frame
    mov rax, [rsp+16]
    mov rdx, [r11 + rax*8]         ; the keyword's name
    mov rdi, rbx
    mov rsi, r12
    mov rcx, r14                   ; kw_names tuple for posonly check
    extern set_unexpected_keyword
    call set_unexpected_keyword     ; rax = 0
    jmp .kw_out

.kw_outer_done:
    mov eax, 1
.kw_out:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.kw_set_raised:                 ; the **kwargs dict refused a name
    mov rdi, r12
    call frame_free             ; as set_unexpected_keyword frees it
    xor eax, eax
    jmp .kw_out
END_FUNC func_bind_kwargs

;; ============================================================================
;; func_dealloc(rdi = PyFuncObject*) -> void
;; Releases references to internal objects and frees the function.
;; ============================================================================
DEF_FUNC_LOCAL func_dealloc
    push rbx
    push r12                ; alignment padding (3 pushes = RSP aligned)

    mov rbx, rdi            ; rbx = func object

    ; DECREF func_code
    mov rdi, [rbx + PyFuncObject.func_code]
    call obj_decref

    ; DECREF func_globals
    mov rdi, [rbx + PyFuncObject.func_globals]
    call obj_decref

    ; DECREF func_name
    mov rdi, [rbx + PyFuncObject.func_name]
    call obj_decref

    ; XDECREF func_defaults (may be NULL)
    mov rdi, [rbx + PyFuncObject.func_defaults]
    test rdi, rdi
    jz .no_defaults
    call obj_decref
.no_defaults:

    ; XDECREF func_closure (may be NULL)
    mov rdi, [rbx + PyFuncObject.func_closure]
    test rdi, rdi
    jz .no_closure
    call obj_decref
.no_closure:

    ; XDECREF func_kwdefaults (may be NULL)
    mov rdi, [rbx + PyFuncObject.func_kwdefaults]
    test rdi, rdi
    jz .no_kwdefaults
    call obj_decref
.no_kwdefaults:

    ; XDECREF func_dict (may be NULL)
    mov rdi, [rbx + PyFuncObject.func_dict]
    test rdi, rdi
    jz .no_func_dict
    call obj_decref
.no_func_dict:
    mov rdi, [rbx + PyFuncObject.func_qualname]
    test rdi, rdi
    jz .no_func_qualname
    DECREF_V rdi, rcx
.no_func_qualname:
    mov rdi, [rbx + PyFuncObject.func_doc]
    test rdi, rdi
    jz .no_func_doc
    DECREF_V rdi, rcx
.no_func_doc:
    mov rdi, [rbx + PyFuncObject.func_annotations]
    test rdi, rdi
    jz .no_func_annos
    call obj_decref
.no_func_annos:
    mov rdi, [rbx + PyFuncObject.func_module]
    test rdi, rdi
    jz .no_func_module
    DECREF_V rdi, rcx
.no_func_module:
    mov rdi, [rbx + PyFuncObject.func_type_params]
    test rdi, rdi
    jz .no_func_tparams
    call obj_decref
.no_func_tparams:
    mov rdi, [rbx + PyFuncObject.func_builtins]
    test rdi, rdi
    jz .no_func_builtins
    DECREF_V rdi, rcx
.no_func_builtins:

    ; Free the function object itself (GC-aware)
    mov rdi, rbx
    call gc_dealloc

    pop r12
    pop rbx
    leave
    ret
END_FUNC func_dealloc

;; ============================================================================
;; func_setattr(PyFuncObject *self, PyObject *name, PyObject *value)
;; Set an arbitrary attribute on a function object.
;; Lazily creates func_dict on first use.
;; rdi = function, rsi = name, rdx = value
;;   -> rax = 0, or -1 with the exception pending
;; Fails: -1
;; ============================================================================
section .bss
;; Where the __code__ mismatch message is composed.
section .text

;; ============================================================================
;; func_setattr(rdi = PyFuncObject*, rsi = name, rdx = value Value) -> rax = 0 or -1
;; ============================================================================
SC_WANT equ 8             ; free variables the new code object needs
SC_HAVE equ 16            ; free variables the function's closure has
SC_FRAME equ 16           ; + 4 pushes = 48, 16-aligned
DEF_FUNC func_setattr, SC_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi            ; rbx = func
    mov r12, rsi            ; r12 = name
    mov r13, rdx            ; r13 = value Value

    ; Check for __kwdefaults__
    lea rdi, [rel fn_attr_kwdefaults]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_kwdefaults

    ; And __defaults__, which is the one that was missing.  Every attribute
    ; named in this function is here for the same reason -- func_getattr
    ; answers it from a FIELD, so an assignment that lands in func_dict reads
    ; back as whatever the `def` was written with.  For __defaults__ nothing
    ; raised and nothing took effect: `f.__defaults__ = (9,)` stored a dict
    ; entry nobody reads, `f.__defaults__` still answered None, and `f(1)`
    ; still wanted both arguments.  collections.namedtuple is built on
    ; exec() followed by `__new__.__defaults__ = tuple(defaults)`, so every
    ; namedtuple with a `defaults=` argument had none.
    lea rdi, [rel fn_attr_defaults]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_defaults

    ; __name__ is stored in its own struct field (read directly by func_getattr),
    ; not in func_dict, matching CPython.
    lea rdi, [rel fn_attr_name]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_name

    ; __qualname__ and __doc__ likewise live in struct fields so assigning them
    ; (e.g. via functools.wraps) leaves func_dict untouched.
    lea rdi, [rel fn_attr_qualname]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_qualname

    lea rdi, [rel fn_attr_doc]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_doc

    ; __module__ too: it was read from the globals every time, so an
    ; assignment landed in func_dict and was never read back.
    lea rdi, [rel fn_attr_module]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_module

    ; So does __annotations__, and it has to go in the field rather than the
    ; dict: func_getattr answers from the field, so an assignment that landed
    ; in func_dict read back as the annotations the def was written with.
    lea rdi, [rel fn_attr_annotations]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_annotations

    CSTRING rdi, "__type_params__"
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_type_params

    ; And __code__, which is how a decorator rewrites a function's body:
    ; `func.__code__ = co.replace(co_flags=...)` is types.coroutine, and the
    ; whole of asyncio is behind it.
    lea rdi, [rel fn_attr_code]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_code

    ; __dict__ replaces func_dict (must be a dict or dict subclass; cannot be deleted).
    CSTRING rdi, "__dict__"
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .set_dict

    ; Read-only function attributes (cannot be set or deleted).
    CSTRING rdi, "__builtins__"
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .fsa_readonly
    CSTRING rdi, "__closure__"
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .fsa_readonly
    CSTRING rdi, "__globals__"
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .fsa_readonly

    ; Deleting an arbitrary attribute (r13 == 0): remove from func_dict or raise AttributeError.
    test r13, r13
    jz .del_attr

    ; Check if func_dict exists; publish lazily via CAS to avoid double alloc.
    mov rdi, [rbx + PyFuncObject.func_dict]
    test rdi, rdi
    jnz .have_dict

    ; Create func_dict lazily
    call dict_new
    mov rdx, rax
    xor eax, eax
    lock cmpxchg [rbx + PyFuncObject.func_dict], rdx
    jz .fsa_dict_installed
    push rax
    push rax
    mov rdi, rdx
    call obj_decref
    pop rdx
    pop rax
.fsa_dict_installed:
    mov rdi, rdx

.have_dict:
    ; dict_set(func_dict, name Value, value Value)
    mov rsi, r12
    mov rdx, r13
    call dict_set       ; err: returned to the caller as is

    ; rax is dict_set's own 0 or -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.set_dict:
    test r13, r13
    jz .sdict_del_err
    V_TEST_PTR r13, rax
    ja .sdict_bad_type
    mov rax, [r13 + PyObject.ob_type]
    IS_TYPE rax, dict_type
    je .sdict_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .sdict_bad_type
.sdict_ok:
    mov rdi, r13
    call obj_incref
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_dict]
    mov [rbx + PyFuncObject.func_dict], r13
    OBJ_UNLOCK rbx
    test rax, rax
    jz .sdict_done
    mov rdi, rax
    call obj_decref
.sdict_done:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sdict_del_err:
    FAIL exc_TypeError_type, "function's dictionary may not be deleted", .fsa_fail
.sdict_bad_type:
    FAIL exc_TypeError_type, "__dict__ must be set to a dictionary", .fsa_fail

.fsa_readonly:
    extern exc_AttributeError_type
    FAIL exc_AttributeError_type, "readonly attribute", .fsa_fail

.del_attr:
    mov rdi, [rbx + PyFuncObject.func_dict]
    test rdi, rdi
    jz .del_missing
    mov rsi, r12
    extern dict_del_opt
    call dict_del_opt           ; err: key is an attribute name str; -1 means absent
    test eax, eax
    jnz .del_missing
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.del_missing:
    mov rdi, rbx
    mov rsi, r12
    extern set_no_attribute_store
    call set_no_attribute_store
    jmp .fsa_fail

.set_qualname:
    ; A string, as CPython requires; cannot be deleted.
    test r13, r13
    jz .sq_type
    mov rdi, r13
    V_TEST_PTR rdi, rax
    ja .sq_type
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .sq_type
.sq_store:
    INCREF_V r13, rax
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_qualname]
    mov [rbx + PyFuncObject.func_qualname], r13
    OBJ_UNLOCK rbx
    test rax, rax
    jz .sq_done
    mov rdi, rax
    DECREF_V rdi, rcx
.sq_done:
    xor eax, eax
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sq_type:
    FAIL exc_TypeError_type, "__qualname__ must be set to a string object", .fsa_fail

.set_code:
    ; A code object, and only a code object: everything that reads func_code
    ; reads its fields without checking.
    test r13, r13
    jz .sc_type
    mov rdi, r13
    V_TEST_PTR rdi, rax
    ja .sc_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, code_type
    jne .sc_type

    extern audit_emit_cstr3
    CSTRING rdi, "object.__setattr__"
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call audit_emit_cstr3
    ERR_M1 .fsa_fail

    ; And one that closes over the same number of names.  The closure tuple
    ; belongs to the FUNCTION and COPY_FREE_VARS copies it into the frame by
    ; the new code's count, so a code object with more free variables reads
    ; past the tuple and increfs whatever is after it.  CPython checks the
    ; two counts and refuses; so does this, with its wording.
    mov rdi, r13
    call func_free_count
    mov [rbp - SC_WANT], rax
    xor ecx, ecx
    mov rdi, [rbx + PyFuncObject.func_closure]
    test rdi, rdi
    jz .sc_compare_count
    mov rcx, [rdi + PyTupleObject.ob_size]
.sc_compare_count:
    mov [rbp - SC_HAVE], rcx
    cmp rcx, rax
    jne .sc_freevars
.sc_counts_ok:
    mov rdi, r13
    call obj_incref
    OBJ_LOCK rbx
    mov r14, [rbx + PyFuncObject.func_code]
    mov [rbx + PyFuncObject.func_code], r13
    OBJ_UNLOCK rbx
    ; Specialized call and property cache readers may still be pinning
    ; the previous code.
    extern ic_read_quiesce
    call ic_read_quiesce
    mov rdi, r14
    call obj_decref
    xor eax, eax
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sc_type:
    FAIL exc_TypeError_type, "__code__ must be set to a code object", .fsa_fail
.sc_freevars:
    ; CPython names the function and both counts, which is the whole of what
    ; makes the message actionable: "k() requires a code object with 1 free
    ; vars, not 2".
    TS_LEA rdi, ts_errbuf
    mov rsi, [rbx + PyFuncObject.func_name]
    test rsi, rsi
    jz .scf_no_name
    lea rsi, [rsi + PyStrObject.data]
    jmp .scf_have_name
.scf_no_name:
    CSTRING rsi, "function"
.scf_have_name:
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "() requires a code object with "
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - SC_HAVE]
    call sc_append_num
    mov rdi, rax
    CSTRING rsi, " free vars, not "
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - SC_WANT]
    call sc_append_num
    TS_LEA rsi, ts_errbuf
    lea rdi, [rel exc_ValueError_type]
    call set_exception
    jmp .fsa_fail
    ud2

.set_annotations:
    ; Accept a dict, None, or NULL (del f.__annotations__).  None and delete
    ; both clear func_annotations so reading __annotations__ yields {}.
    test r13, r13
    jz .sa_clear
    IS_NONE r13
    je .sa_clear
    mov rdi, r13
    V_TEST_PTR rdi, rax
    ja .sa_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, dict_type
    jne .sa_type
    INCREF_V r13, rax
    jmp .sa_store
.sa_clear:
    xor r13d, r13d
.sa_store:
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_annotations]
    mov [rbx + PyFuncObject.func_annotations], r13
    OBJ_UNLOCK rbx
    test rax, rax
    jz .sa_done
    mov rdi, rax
    call obj_decref
.sa_done:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sa_type:
    FAIL exc_TypeError_type, "__annotations__ must be set to a dict object", .fsa_fail

.set_type_params:
    test r13, r13
    jz .stp_type
    mov rdi, r13
    V_TEST_PTR rdi, rax
    ja .stp_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    jne .stp_type
    INCREF r13
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_type_params]
    mov [rbx + PyFuncObject.func_type_params], r13
    OBJ_UNLOCK rbx
    test rax, rax
    jz .sa_done
    mov rdi, rax
    call obj_decref
    jmp .sa_done
.stp_type:
    FAIL exc_TypeError_type, "__type_params__ must be set to a tuple", .fsa_fail

.set_module:
    ; Anything, including None, as CPython's func_set_module takes; a delete
    ; stores None the way CPython's does rather than restoring the default.
    test r13, r13
    jnz .smod_have
    LOAD_NONE r13
.smod_have:
    INCREF_V r13, rax
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_module]
    mov [rbx + PyFuncObject.func_module], r13
    OBJ_UNLOCK rbx
    test rax, rax
    jz .sd_done
    mov rdi, rax
    DECREF_V rdi, rcx
    jmp .sd_done

.set_doc:
    ; __doc__ takes anything, including None, as CPython's does.
    INCREF_V r13, rax
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_doc]
    mov [rbx + PyFuncObject.func_doc], r13
    OBJ_UNLOCK rbx
    test rax, rax
    jz .sd_done
    mov rdi, rax
    DECREF_V rdi, rcx
.sd_done:
    xor eax, eax
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.set_name:
    ; It must be a str; CPython raises for anything else.
    mov rdi, r13
    V_TEST_PTR rdi, rax
    ja .set_name_type_error
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .set_name_type_error
    mov rax, r13
    INCREF rax
    OBJ_LOCK rbx
    mov rdi, [rbx + PyFuncObject.func_name]
    mov [rbx + PyFuncObject.func_name], rax
    OBJ_UNLOCK rbx
    test rdi, rdi
    jz .set_name_done
    call obj_decref
.set_name_done:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.set_name_type_error:
    FAIL exc_TypeError_type, "__name__ must be set to a string object", .fsa_fail

.set_defaults:
    ; A delete arrives as a NULL Value, and None means the same thing: no
    ; defaults.  Everything else must be a tuple -- CPython's setter says so,
    ; and with no setter at all a list was accepted in silence.
    test r13, r13
    jz .set_defaults_clear
    LOAD_NONE rax
    cmp r13, rax
    je .set_defaults_clear
    ; An int or float immediate is not a tuple either, and dereferencing one
    ; to read ob_type would read the number.
    V_TEST_PTR r13, r14
    ja .set_defaults_type_error
    mov rax, [r13 + PyObject.ob_type]
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    je .set_defaults_store
    ; A tuple SUBCLASS is accepted, because CPython's PyTuple_Check is.
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jz .set_defaults_type_error
.set_defaults_store:
    CSTRING rdi, "object.__setattr__"
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call audit_emit_cstr3
    ERR_M1 .fsa_fail
    mov rdi, r13
    call obj_incref
    OBJ_LOCK rbx
    mov rdi, [rbx + PyFuncObject.func_defaults]
    mov [rbx + PyFuncObject.func_defaults], r13
    OBJ_UNLOCK rbx
    test rdi, rdi
    jz .setattr_done
    call obj_decref
    jmp .setattr_done

.set_defaults_clear:
    extern audit_emit_cstr2
    CSTRING rdi, "object.__delattr__"
    mov rsi, rbx
    mov rdx, r12
    call audit_emit_cstr2
    ERR_M1 .fsa_fail
    OBJ_LOCK rbx
    mov rdi, [rbx + PyFuncObject.func_defaults]
    mov qword [rbx + PyFuncObject.func_defaults], 0
    OBJ_UNLOCK rbx
    test rdi, rdi
    jz .setattr_done
    call obj_decref
    jmp .setattr_done

.set_defaults_type_error:
    FAIL exc_TypeError_type, "__defaults__ must be set to a tuple object", .fsa_fail

.set_kwdefaults:
    ; func_call reads this field with dict_get, so allow only a dict, None, or
    ; NULL (mapping both NULL and None to "no kw-only defaults", matching CPython).
    test r13, r13
    jz .set_kwd_clear
    LOAD_NONE rax
    cmp r13, rax
    je .set_kwd_clear
    ; An int or float immediate has no ob_type to read.
    V_TEST_PTR r13, r14
    ja .set_kwd_type_error
    mov rax, [r13 + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .set_kwd_store
    ; A dict SUBCLASS is accepted, because CPython's PyDict_Check is.
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jz .set_kwd_type_error
.set_kwd_store:
    CSTRING rdi, "object.__setattr__"
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call audit_emit_cstr3
    ERR_M1 .fsa_fail
    mov rdi, r13
    call obj_incref
    OBJ_LOCK rbx
    mov rdi, [rbx + PyFuncObject.func_kwdefaults]
    mov [rbx + PyFuncObject.func_kwdefaults], r13
    OBJ_UNLOCK rbx
    test rdi, rdi
    jz .setattr_done
    call obj_decref
    jmp .setattr_done

.set_kwd_clear:
    CSTRING rdi, "object.__delattr__"
    mov rsi, rbx
    mov rdx, r12
    call audit_emit_cstr2
    ERR_M1 .fsa_fail
    OBJ_LOCK rbx
    mov rdi, [rbx + PyFuncObject.func_kwdefaults]
    mov qword [rbx + PyFuncObject.func_kwdefaults], 0
    OBJ_UNLOCK rbx
    test rdi, rdi
    jz .setattr_done
    call obj_decref
    jmp .setattr_done

.set_kwd_type_error:
    FAIL exc_TypeError_type, "__kwdefaults__ must be set to a dict object", .fsa_fail

.setattr_done:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fsa_fail:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC func_setattr


;; ============================================================================
;; sc_append_num(rdi = dest, rsi = a small count) -> rax = the NUL it wrote
;; Decimal, for the __code__ message; the counts are small by construction.
;; ============================================================================
SAN_END   equ 8            ; the NUL the digits are written back from
SAN_FRAME equ 32           ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sc_append_num, SAN_FRAME
    mov rax, rsi
    lea rcx, [rbp - SAN_END]
    mov byte [rcx], 0
.san_loop:
    xor edx, edx
    mov r8d, 10
    div r8
    add dl, '0'
    dec rcx
    mov [rcx], dl
    test rax, rax
    jnz .san_loop
    mov rsi, rcx
    call rbt_append_cstr
    leave
    ret
END_FUNC sc_append_num

;; ============================================================================
;; func_free_count(rdi = a code object) -> rax = how many free variables it has
;;
;; The count CO_FAST_FREE marks in co_localspluskinds, which is what
;; COPY_FREE_VARS copies out of the function's closure tuple.
;; ============================================================================
DEF_FUNC_LOCAL func_free_count
    xor eax, eax
    mov rcx, [rdi + PyCodeObject.co_localspluskinds]
    test rcx, rcx
    jz .ffc_done
    mov rsi, [rcx + PyBytesObject.ob_size]
    xor edx, edx
.ffc_scan:
    cmp rdx, rsi
    jae .ffc_done
    movzx r8d, byte [rcx + PyBytesObject.data + rdx]
    test r8d, CO_FAST_FREE
    jz .ffc_next
    inc rax
.ffc_next:
    inc rdx
    jmp .ffc_scan
.ffc_done:
    leave
    ret
END_FUNC func_free_count

;; ============================================================================
;; func_getattr(PyFuncObject *self, PyObject *name) -> PyObject* or NULL
;; Get an attribute from a function. Checks func_dict for arbitrary attrs.
;; rdi = function, rsi = name
;; ============================================================================
extern str_type
extern str_from_cstr_heap
DEF_FUNC func_getattr
    push rbx
    push r12

    mov rbx, rdi            ; rbx = func
    mov r12, rsi            ; r12 = name

    ; Check for __name__
    lea rdi, [rel fn_attr_name]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_name

    ; Check for __qualname__
    lea rdi, [rel fn_attr_qualname]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_qualname

    ; Check for __kwdefaults__
    lea rdi, [rel fn_attr_kwdefaults]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_kwdefaults

    ; Check for __code__
    lea rdi, [rel fn_attr_code]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_code

    ; Check for __defaults__
    lea rdi, [rel fn_attr_defaults]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_defaults

    ; Check for __closure__
    lea rdi, [rel fn_attr_closure]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_closure

    ; Check for __globals__
    lea rdi, [rel fn_attr_globals]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_globals

    ; Check for __builtins__
    CSTRING rdi, "__builtins__"
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_builtins

    ; Check for __type_params__
    CSTRING rdi, "__type_params__"
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_type_params

    ; Check for __doc__
    lea rdi, [rel fn_attr_doc]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_doc

    ; Check for __module__
    lea rdi, [rel fn_attr_module]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_module

    ; Check for __annotations__
    lea rdi, [rel fn_attr_annotations]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_annotations

    ; Check for __dict__
    lea rdi, [rel fn_attr_dict]
    lea rsi, [r12 + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .return_dict

    ; Check func_dict for arbitrary attrs
    mov rdi, [rbx + PyFuncObject.func_dict]
    test rdi, rdi
    jz .not_found

    mov rsi, r12
    call dict_get
    ERR_PENDING .not_found
    test rax, rax
    jz .not_found

    ; Found in dict - already owned from dict_get
    pop r12
    pop rbx
    leave
    ret

.return_name:
    mov rax, [rbx + PyFuncObject.func_name]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.return_qualname:
    mov rdi, rbx
    pop r12
    pop rbx
    leave
    jmp func_qualname_owned

.return_annotations:
    ; MAKE_FUNCTION hands them over as a TUPLE of alternating name and value,
    ; which is what the compiler builds and what costs nothing when nobody
    ; asks.  Reading the attribute is where it becomes a dict, and the dict
    ; is stored back: `f.__annotations__["x"] = int` has to stick, and
    ; typing.get_type_hints reads it more than once.
    ;
    ; r13/r14/r15 are the caller's; this arm is the only one here that needs
    ; more than rbx and r12, so it saves and restores them itself.
    mov rax, [rbx + PyFuncObject.func_annotations]
    test rax, rax
    jz .fa_make_empty
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .return_ptr_attr        ; folded already
    push r13
    push r14
    push r15
    sub rsp, 8                  ; three pushes: keep the calls aligned
    mov r13, rax                ; the tuple
    call dict_new
    test rax, rax
    jz .fa_failed
    mov r14, rax                ; the dict
    xor r15d, r15d
.fa_pair:
    mov rax, [r13 + PyTupleObject.ob_size]
    lea rcx, [r15 + 1]
    cmp rcx, rax
    jge .fa_folded
    mov rax, [r13 + PyTupleObject.ob_item]
    mov rsi, [rax + r15*8]      ; the name
    mov rdx, [rax + r15*8 + 8]  ; the value
    mov rdi, r14
    call dict_set_str
    add r15, 2
    jmp .fa_pair
.fa_folded:
    mov [rbx + PyFuncObject.func_annotations], r14
    mov rdi, r13
    call obj_decref             ; the tuple, replaced by the dict
    mov rax, r14
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp .return_ptr_attr
.fa_failed:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp .not_found

.fa_make_empty:
    ; A function written without annotations still answers a dict, and the
    ; same dict every time, because assigning into it is ordinary Python.
    call dict_new
    test rax, rax
    jz .not_found
    mov [rbx + PyFuncObject.func_annotations], rax
    jmp .return_ptr_attr

.return_dict:
    mov rax, [rbx + PyFuncObject.func_dict]
    test rax, rax
    jnz .return_dict_obj
    ; Create empty dict if none exists
    call dict_new
    mov [rbx + PyFuncObject.func_dict], rax
.return_dict_obj:
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.return_defaults:
    CSTRING rdi, "object.__getattr__"
    mov rsi, rbx
    mov rdx, r12
    call audit_emit_cstr2
    ERR_M1 .not_found
    ; The field was always there; nothing exposed it.
    mov rax, [rbx + PyFuncObject.func_defaults]
    jmp .return_or_none

.return_closure:
    mov rax, [rbx + PyFuncObject.func_closure]
    jmp .return_or_none

.return_globals:
    mov rax, [rbx + PyFuncObject.func_globals]

.return_or_none:
    test rax, rax
    jnz .return_ptr_attr
    LOAD_NONE rax
.return_ptr_attr:
    INCREF rax
.return_owned_val:
    pop r12
    pop rbx
    leave
    ret

.return_doc:
    ; An assignment wins over the source docstring.  It goes in the field now
    ; -- CPython keeps __doc__ on the function, so f.__dict__ stays empty --
    ; and the dict is still consulted after it, for anything that wrote there
    ; directly.  collections.namedtuple writes docstrings this way.
    mov rax, [rbx + PyFuncObject.func_doc]
    test rax, rax
    jz .doc_try_dict
    ; __doc__ takes any object, so the field holds a Value: f.__doc__ = 12345
    ; is legal, and an INCREF that dereferences it is a segfault.
    INCREF_V rax, rcx
    pop r12
    pop rbx
    leave
    ret

.doc_try_dict:
    mov rdi, [rbx + PyFuncObject.func_dict]
    test rdi, rdi
    jz .doc_from_code
    mov rsi, r12
    call dict_get
    ERR_PENDING .not_found
    test rax, rax
    jz .doc_from_code
    pop r12
    pop rbx
    leave
    ret

.doc_from_code:
    ; Otherwise a docstring is co_consts[0] when it is a string, exactly as
    ; CPython builds __doc__ at function creation.
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_code]
    test rax, rax
    jz .doc_unlock_none
    mov rax, [rax + PyCodeObject.co_consts]
    test rax, rax
    jz .doc_unlock_none
    cmp qword [rax + PyTupleObject.ob_size], 0
    jle .doc_unlock_none
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax]
    V_TEST_PTR rax, rcx
    ja .doc_unlock_none
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .doc_unlock_none
    INCREF_OBJ rax, rcx
    OBJ_UNLOCK rbx
    jmp .return_owned_val
.doc_unlock_none:
    OBJ_UNLOCK rbx
.doc_none:
    RET_NONE
    jmp .return_owned_val

.return_module:
    ; __module__ is snapshotted at creation (and updatable via setattr);
    ; NULL means no __name__ was in globals (or cleared), which reads as None.
    OBJ_LOCK rbx
    mov rax, [rbx + PyFuncObject.func_module]
    test rax, rax
    jz .doc_unlock_none
    INCREF_V rax, rcx
    OBJ_UNLOCK rbx
    jmp .return_owned_val

.return_code:
    CSTRING rdi, "object.__getattr__"
    mov rsi, rbx
    mov rdx, r12
    call audit_emit_cstr2
    ERR_M1 .not_found
    mov rdi, rbx
    pop r12
    pop rbx
    leave
    jmp func_get_code

.return_kwdefaults:
    CSTRING rdi, "object.__getattr__"
    mov rsi, rbx
    mov rdx, r12
    call audit_emit_cstr2
    ERR_M1 .not_found
    mov rax, [rbx + PyFuncObject.func_kwdefaults]
    test rax, rax
    jnz .return_kwdefaults_obj
    ; Return None if no kwdefaults
    xor eax, eax
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.return_kwdefaults_obj:
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.return_builtins:
    mov rax, [rbx + PyFuncObject.func_builtins]
    test rax, rax
    jz .rb_default
    INCREF_V rax, rcx
    jmp .rb_ret
.rb_default:
    mov rax, [rel builtins_dict_global]
    test rax, rax
    jz .not_found
    INCREF rax
.rb_ret:
    pop r12
    pop rbx
    leave
    ret

.return_type_params:
    mov rax, [rbx + PyFuncObject.func_type_params]
    test rax, rax
    jz .rtp_empty
    INCREF rax
    jmp .rb_ret
.rtp_empty:
    extern empty_tuple_singleton
    lea rax, [rel empty_tuple_singleton]
    pop r12
    pop rbx
    leave
    ret

.not_found:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC func_getattr

;; ============================================================================
;; func_repr(PyFuncObject *self) -> PyStrObject*
;; "<function NAME at 0x...>", using the qualified name (distinguishing `f`,
;; `C.m`, and `<lambda>`).
;; rdi = function object
;; ============================================================================
DEF_FUNC_LOCAL func_repr
    push rbx
    push r12
    mov rbx, rdi
    call func_qualname_owned
    mov r12, rax
    xor edx, edx
    test r12, r12
    jz .fr_build
    lea rdx, [r12 + PyStrObject.data]
.fr_build:
    mov rdi, rbx
    lea rsi, [rel func_repr_str]
    extern obj_repr_named_at
    call obj_repr_named_at
    mov rbx, rax
    DECREF_V r12, rcx
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC func_repr

;; ============================================================================
;; set_too_many_positional(PyFuncObject *func, int nargs_given, int kwonly_given, PyCodeObject *code)
;;   -> rax = 0, always, with the TypeError pending
;; CPython's message:
;;   "qualname() takes N positional arguments but M were given"
;;   or "qualname() takes from N to M positional arguments but K were given"
;;   or "... but M positional argument(s) (and K keyword-only argument(s)) were given"
;; rdi = func, esi = nargs_given, edx = kwonly_given
;; ============================================================================
RTMP_BUF      equ 320
RTMP_SINGULAR equ RTMP_BUF + 8
RTMP_KWONLY   equ RTMP_BUF + 16
RTMP_CODE     equ RTMP_BUF + 24
RTMP_FRAME    equ RTMP_BUF + 32
DEF_FUNC_LOCAL set_too_many_positional, RTMP_FRAME
    push rbx
    push r12
    mov [rbp - RTMP_CODE], rcx
    mov rbx, rdi               ; func
    mov r12d, esi              ; nargs_given
    mov qword [rbp - RTMP_SINGULAR], 0
    movsxd rax, edx
    mov [rbp - RTMP_KWONLY], rax

    ; Get qualname C-string (prefer overridden func_qualname over co_qualname)
    mov rdi, [rbx + PyFuncObject.func_qualname]
    test rdi, rdi
    jnz .rtmp_have_name
    mov rax, [rbp - RTMP_CODE]
    mov rdi, [rax + PyCodeObject.co_qualname]
    test rdi, rdi
    jnz .rtmp_have_name
    mov rdi, [rbx + PyFuncObject.func_name]
.rtmp_have_name:
    lea rsi, [rdi + PyStrObject.data]   ; rsi = qualname cstr

    ; Get code object stats
    mov rdi, [rbp - RTMP_CODE]
    mov eax, [rdi + PyCodeObject.co_argcount]
    ; eax = max positional args

    ; Compute min_args = co_argcount - len(func_defaults)
    mov ecx, eax               ; ecx = max_args
    mov rdi, [rbx + PyFuncObject.func_defaults]
    test rdi, rdi
    jz .rtmp_no_defaults
    mov edx, [rdi + PyTupleObject.ob_size]
    sub ecx, edx               ; ecx = min_args
    test ecx, ecx
    jns .rtmp_have_min
    xor ecx, ecx              ; clamp to 0
    jmp .rtmp_have_min
.rtmp_no_defaults:
    mov ecx, eax               ; min = max (no defaults)
.rtmp_have_min:
    ; ecx = min_args, eax = max_args, r12d = given, rsi = qualname cstr

    ; Build message in stack buffer [rbp - RTMP_BUF]
    lea rdi, [rbp - RTMP_BUF]
    push rax                   ; save max_args
    push rcx                   ; save min_args

    ; Copy qualname
.rtmp_copy_name:
    mov al, [rsi]
    test al, al
    jz .rtmp_name_done
    mov [rdi], al
    inc rdi
    inc rsi
    jmp .rtmp_copy_name
.rtmp_name_done:

    ; Append "() takes "
    mov dword [rdi], '() t'
    mov dword [rdi+4], 'akes'
    mov byte [rdi+8], ' '
    add rdi, 9

    pop rcx                    ; min_args
    pop rax                    ; max_args

    cmp ecx, eax
    je .rtmp_exact_count

    ; "from {min} to {max} "
    mov dword [rdi], 'from'
    mov byte [rdi+4], ' '
    add rdi, 5
    push rax                   ; save max
    mov eax, ecx               ; min_args
    call .rtmp_itoa
    mov dword [rdi], ' to '
    add rdi, 4
    pop rax                    ; max_args
    call .rtmp_itoa
    jmp .rtmp_msg_cont

.rtmp_exact_count:
    ; Just "{max} "
    cmp eax, 1
    jne .rtmp_exact_plural
    mov qword [rbp - RTMP_SINGULAR], 1
.rtmp_exact_plural:
    call .rtmp_itoa

.rtmp_msg_cont:
    ; " positional argument(s) but {given} were given"
    push rdi
    lea rsi, [rel rtmp_pos_args]
    cmp qword [rbp - RTMP_SINGULAR], 0
    je .rtmp_pos_plural
    lea rsi, [rel rtmp_pos_arg]
.rtmp_pos_plural:
    call .rtmp_strcpy
    pop rdi
    add rdi, rax               ; advance by length

    mov eax, r12d              ; given
    call .rtmp_itoa

    cmp qword [rbp - RTMP_KWONLY], 0
    jne .rtmp_with_kwonly

    ; " were given" or " was given"
    cmp r12d, 1
    je .rtmp_was
    push rdi
    lea rsi, [rel rtmp_were_given]
    call .rtmp_strcpy
    pop rdi
    add rdi, rax
    jmp .rtmp_finish

.rtmp_was:
    push rdi
    lea rsi, [rel rtmp_was_given]
    call .rtmp_strcpy
    pop rdi
    add rdi, rax
    jmp .rtmp_finish

.rtmp_with_kwonly:
    ; " positional argument(s) (and K keyword-only argument(s)) were given"
    push rdi
    lea rsi, [rel rtmp_given_pos_args]
    cmp r12d, 1
    jne .rtmp_gpos_pl
    lea rsi, [rel rtmp_given_pos_arg]
.rtmp_gpos_pl:
    call .rtmp_strcpy
    pop rdi
    add rdi, rax
    mov eax, [rbp - RTMP_KWONLY]
    call .rtmp_itoa
    push rdi
    lea rsi, [rel rtmp_given_kwo_args]
    cmp qword [rbp - RTMP_KWONLY], 1
    jne .rtmp_gkwo_pl
    lea rsi, [rel rtmp_given_kwo_arg]
.rtmp_gkwo_pl:
    call .rtmp_strcpy
    pop rdi
    add rdi, rax

.rtmp_finish:
    mov byte [rdi], 0          ; null terminate

    ; Raise TypeError with buffer
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RTMP_BUF]
    call set_exception
    pop r12
    pop rbx
    leave
    ret

; Mini itoa: convert eax to decimal at [rdi], advance rdi
.rtmp_itoa:
    push rbx
    push rcx
    test eax, eax
    jnz .rtmp_itoa_nonzero
    mov byte [rdi], '0'
    inc rdi
    pop rcx
    pop rbx
    ret
.rtmp_itoa_nonzero:
    ; Handle negative
    test eax, eax
    jns .rtmp_itoa_pos
    mov byte [rdi], '-'
    inc rdi
    neg eax
.rtmp_itoa_pos:
    ; Push digits in reverse
    xor ecx, ecx              ; digit count
    mov ebx, 10
.rtmp_itoa_div:
    xor edx, edx
    div ebx
    add dl, '0'
    push rdx
    inc ecx
    test eax, eax
    jnz .rtmp_itoa_div
    ; Pop digits in order
.rtmp_itoa_pop:
    pop rax
    mov [rdi], al
    inc rdi
    dec ecx
    jnz .rtmp_itoa_pop
    pop rcx
    pop rbx
    ret

; Mini strcpy: copy rsi to [rdi], return length in rax
.rtmp_strcpy:
    xor eax, eax
.rtmp_strcpy_loop:
    mov cl, [rsi + rax]
    test cl, cl
    jz .rtmp_strcpy_done
    mov [rdi + rax], cl
    inc rax
    jmp .rtmp_strcpy_loop
.rtmp_strcpy_done:
    ret

END_FUNC set_too_many_positional

section .rodata
rtmp_pos_args:       db " positional arguments but ", 0
rtmp_pos_arg:        db " positional argument but ", 0
rtmp_were_given:     db " were given", 0
rtmp_was_given:      db " was given", 0
rtmp_given_pos_args: db " positional arguments (and ", 0
rtmp_given_pos_arg:  db " positional argument (and ", 0
rtmp_given_kwo_args: db " keyword-only arguments) were given", 0
rtmp_given_kwo_arg:  db " keyword-only argument) were given", 0

section .text

;; ============================================================================
;; Data section
;; ============================================================================
section .rodata

func_name_str:  db "function", 0
func_repr_str:  db "function", 0
fn_attr_name:   db "__name__", 0
fn_attr_annotations: db "__annotations__", 0
fn_attr_dict:   db "__dict__", 0
fn_attr_code:   db "__code__", 0
fn_attr_kwdefaults: db "__kwdefaults__", 0
fn_attr_qualname: db "__qualname__", 0
fn_attr_defaults: db "__defaults__", 0
fn_attr_closure: db "__closure__", 0
fn_attr_globals: db "__globals__", 0
fn_attr_doc:    db "__doc__", 0
fn_attr_module: db "__module__", 0
fn_dunder_name_key: db "__name__", 0

section .data
; func_type - Type object for function objects
align 8
global func_type
func_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq func_name_str        ; tp_name
    dq PyFuncObject_size    ; tp_basicsize
    dq func_dealloc         ; tp_dealloc
    dq func_repr            ; tp_repr
    dq func_repr            ; tp_str
    dq 0                    ; tp_hash
    dq func_call            ; tp_call
    dq func_getattr         ; tp_getattr
    dq func_setattr         ; tp_setattr
    dq 0                    ; tp_richcompare
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq func_construct        ; tp_new
    dq 0                    ; tp_as_number
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    dq 0                    ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL | TYPE_FLAG_SHARDED_RC  ; tp_flags
    dq 0                    ; tp_bases
    dq func_traverse                        ; tp_traverse
    dq func_clear                        ; tp_clear
    dq 0       ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq func_tp_descr_get        ; tp_descr_get
    dq 0                        ; tp_descr_set

;; ============================================================================
;; (was src/pyo/cell.asm)
;; ============================================================================

section .text


;; ============================================================================
;; func_tp_descr_get(rdi = func, rsi = obj_or_0, rdx = owner) -> rax Value
;; ============================================================================
global func_tp_descr_get
DEF_FUNC_BARE func_tp_descr_get
    test rsi, rsi
    jz .ftdg_self
    extern method_new
    jmp method_new
.ftdg_self:
    mov rax, rdi
    INCREF rax
    ret
END_FUNC func_tp_descr_get

;; ============================================================================
;; cell_new(rdi = contents Value) -> PyCellObject*
;; Create a new cell holding the Value (0 for an empty cell), INCREFing it.
;; ============================================================================
DEF_FUNC cell_new
    push rbx
    push r12
    mov rbx, rdi               ; contents Value

    mov edi, PyCellObject_size
    lea rsi, [rel cell_type]
    call gc_alloc
    ; rax = new cell (ob_ref_local=1, ob_tid and ob_type set)
    INCREF_V rbx, r12
    mov [rax + PyCellObject.ob_ref], rbx

    ; Track in GC
    mov r12, rax               ; the cell, across gc_track
    mov rdi, rax
    call gc_track
    mov rax, r12

.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC cell_new

;; ============================================================================
;; func_construct(rdi = type, rsi = args, rdx = nargs) -> the new function
;;
;; tp_new: types.FunctionType(code, globals, name=None, argdefs=None,
;; closure=None) -- 3.12's five; kwdefaults arrives in 3.13.  What code that builds a function from a
;; code object reaches for -- copying one with a new closure or new globals,
;; cloudpickle, attrs' and dataclasses' relatives -- and it was "cannot create
;; 'function' instances".  The closure has to match the code's free
;; variables one for one, as CPython requires, or the first LOAD_DEREF reads
;; past the tuple.
;; Fails: 0
;; ============================================================================
FCN_CODE  equ 48            ; the six slots, in parameter order, lowest first
FCN_GLOB  equ 40
FCN_NAME  equ 32
FCN_DEFS  equ 24
FCN_CLOS  equ 16
FCN_SPARE equ 8             ; the binder's sixth slot; 3.13 has kwdefaults
FCN_ARGS  equ 56
FCN_NPOS  equ 64
FCN_FUNC  equ 72
FCN_FRAME equ 80
DEF_FUNC_LOCAL func_construct, FCN_FRAME
    mov [rbp - FCN_ARGS], rsi
    xor eax, eax
    mov [rbp - FCN_CODE], rax
    mov [rbp - FCN_GLOB], rax
    mov [rbp - FCN_NAME], rax
    mov [rbp - FCN_DEFS], rax
    mov [rbp - FCN_CLOS], rax
    mov [rbp - FCN_SPARE], rax
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel fcn_kwnames]
    lea rcx, [rbp - FCN_CODE]
    extern math_bind_kw
    call math_bind_kw
    ERR_M1 .fcn_fail
    cmp rax, 5
    ja .fcn_arity
    mov [rbp - FCN_NPOS], rax
    xor ecx, ecx
.fcn_pos:
    cmp rcx, [rbp - FCN_NPOS]
    jae .fcn_bound
    mov rdx, [rbp - FCN_ARGS]
    mov rdx, [rdx + rcx * 8]
    lea rax, [rbp - FCN_CODE]
    mov [rax + rcx * 8], rdx
    inc rcx
    jmp .fcn_pos
.fcn_bound:
    ; code: a code object.  globals: a dict.
    mov rax, [rbp - FCN_CODE]
    test rax, rax
    jz .fcn_arity
    V_TEST_PTR rax, rcx
    ja .fcn_bad_code
    IS_OBJ_TYPE rax, code_type
    jne .fcn_bad_code
    mov rax, [rbp - FCN_GLOB]
    test rax, rax
    jz .fcn_arity
    V_TEST_PTR rax, rcx
    ja .fcn_bad_globals
    IS_OBJ_TYPE rax, dict_type
    jne .fcn_bad_globals
    ; None is "not given" for the four optional ones.
    LOAD_NONE rcx
    lea rdx, [rbp - FCN_NAME]           ; name, argdefs, closure
    lea rsi, [rbp - FCN_SPARE]
.fcn_unnone:
    cmp [rdx], rcx
    jne .fcn_unnone_next
    mov qword [rdx], 0
.fcn_unnone_next:
    add rdx, 8
    cmp rdx, rsi
    jb .fcn_unnone
    ; name: a str.  argdefs and closure: tuples.  kwdefaults: a dict.
    mov rax, [rbp - FCN_NAME]
    test rax, rax
    jz .fcn_name_ok
    V_TEST_PTR rax, rcx
    ja .fcn_bad_name
    IS_OBJ_TYPE rax, str_type
    jne .fcn_bad_name
.fcn_name_ok:
    mov rax, [rbp - FCN_DEFS]
    test rax, rax
    jz .fcn_defs_ok
    V_TEST_PTR rax, rcx
    ja .fcn_bad_defs
    IS_OBJ_TYPE rax, tuple_type
    jne .fcn_bad_defs
.fcn_defs_ok:
    mov rdi, [rbp - FCN_CODE]
    call func_free_count
    mov rcx, [rbp - FCN_CLOS]
    test rcx, rcx
    jnz .fcn_have_clos
    test rax, rax
    jnz .fcn_need_clos
    jmp .fcn_clos_ok
.fcn_have_clos:
    V_TEST_PTR rcx, rdx
    ja .fcn_bad_clos
    IS_OBJ_TYPE rcx, tuple_type
    jne .fcn_bad_clos
    cmp rax, [rcx + PyTupleObject.ob_size]
    jne .fcn_clos_len
.fcn_clos_ok:

.fcn_make:
    extern audit_emit_cstr1
    CSTRING rdi, "function.__new__"
    mov rsi, [rbp - FCN_CODE]
    call audit_emit_cstr1
    ERR_M1 .fcn_fail
    mov rdi, [rbp - FCN_CODE]
    mov rsi, [rbp - FCN_GLOB]
    call func_new
    mov [rbp - FCN_FUNC], rax
%macro FCN_STORE 2              ; %1 = slot, %2 = PyFuncObject field
    mov rax, [rbp - %1]
    test rax, rax
    jz %%skip
    INCREF rax
    mov rcx, [rbp - FCN_FUNC]
    mov rdi, [rcx + PyFuncObject.%2]
    mov [rcx + PyFuncObject.%2], rax
    test rdi, rdi
    jz %%skip
    call obj_decref
%%skip:
%endmacro
    FCN_STORE FCN_NAME, func_name
    FCN_STORE FCN_DEFS, func_defaults
    FCN_STORE FCN_CLOS, func_closure
    mov rax, [rbp - FCN_FUNC]
    leave
    ret

.fcn_arity:
    FAIL exc_TypeError_type, "function() takes at most 5 arguments", .fcn_fail
.fcn_bad_code:
    FAIL exc_TypeError_type, "function() argument 'code' must be code", .fcn_fail
.fcn_bad_globals:
    FAIL exc_TypeError_type, "function() argument 'globals' must be dict", .fcn_fail
.fcn_bad_name:
    FAIL exc_TypeError_type, "arg 3 (name) must be None or string", .fcn_fail
.fcn_bad_defs:
    FAIL exc_TypeError_type, "arg 4 (defaults) must be None or tuple", .fcn_fail
.fcn_bad_clos:
    FAIL exc_TypeError_type, "arg 5 (closure) must be tuple", .fcn_fail
.fcn_need_clos:
    FAIL exc_TypeError_type, "arg 5 (closure) must be tuple", .fcn_fail
.fcn_clos_len:
    FAIL exc_ValueError_type, "closure does not match the code object's free variables", .fcn_fail
.fcn_fail:
    RET_NULL
    leave
    ret
END_FUNC func_construct

section .rodata
fcn_kw_code:     db "code", 0
fcn_kw_globals:  db "globals", 0
fcn_kw_name:     db "name", 0
fcn_kw_argdefs:  db "argdefs", 0
fcn_kw_closure:  db "closure", 0
align 8
fcn_kwnames: dq fcn_kw_code, fcn_kw_globals, fcn_kw_name, fcn_kw_argdefs
             dq fcn_kw_closure, 0
section .text

;; ============================================================================
;; cell_construct(rdi = type, rsi = args, rdx = nargs) -> the new cell
;;
;; tp_new: types.CellType() is an empty cell and types.CellType(x) holds x,
;; which is how code builds a closure by hand for types.FunctionType.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL cell_construct
    xor edi, edi
    test rdx, rdx
    jz .cc_make
    cmp rdx, 1
    jne .cc_arity
    mov rdi, [rsi]
.cc_make:
    call cell_new
    leave
    ret
.cc_arity:
    SET_EXC exc_TypeError_type, "cell expected at most 1 argument"
    RET_NULL
    leave
    ret
END_FUNC cell_construct



;; ============================================================================
;; cell_dealloc(rdi = PyCellObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL cell_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyCellObject.ob_ref]
    DECREF_V rdi, rsi

.free:
    mov rdi, rbx
    call gc_dealloc

    pop rbx
    leave
    ret
END_FUNC cell_dealloc

;; ============================================================================
;; cell_repr(PyCellObject *self) -> PyStrObject*
;; "<cell at 0x...: empty>" or "<cell at 0x...: <type> object at 0x...>"
;; ============================================================================
CR_SELF  equ 8
CR_VAL   equ 16
CR_TNAME equ 24
CR_BUF   equ 32
CR_CAP   equ 40
CR_FRAME equ 48                 ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL cell_repr, CR_FRAME
    mov [rbp - CR_SELF], rdi
    mov rsi, [rdi + PyCellObject.ob_ref]
    mov [rbp - CR_VAL], rsi
    test rsi, rsi
    jz .cr_empty

    mov rdi, rsi
    extern value_type
    call value_type
    mov rdx, [rax + PyTypeObject.tp_name]
    mov [rbp - CR_TNAME], rdx
    mov rdi, rdx
    extern ap_strlen
    call ap_strlen
    lea rdi, [rax + 80]
    mov [rbp - CR_CAP], rdi
    extern ap_malloc
    call ap_malloc
    mov [rbp - CR_BUF], rax
    mov rdi, rax
    mov rsi, [rbp - CR_CAP]
    CSTRING rdx, "<cell at 0x%lx: %s object at 0x%lx>"
    mov rcx, [rbp - CR_SELF]
    mov r8, [rbp - CR_TNAME]
    mov r9, [rbp - CR_VAL]
    xor eax, eax
    extern snprintf
    call snprintf
    mov rdi, [rbp - CR_BUF]
    call str_from_cstr_heap
    mov [rbp - CR_CAP], rax
    mov rdi, [rbp - CR_BUF]
    extern ap_free
    call ap_free
    mov rax, [rbp - CR_CAP]
    leave
    ret

.cr_empty:
    sub rsp, 64
    mov rdi, rsp
    mov esi, 64
    CSTRING rdx, "<cell at 0x%lx: empty>"
    mov rcx, [rbp - CR_SELF]
    xor eax, eax
    call snprintf
    mov rdi, rsp
    call str_from_cstr_heap
    add rsp, 64
    leave
    ret
END_FUNC cell_repr

;; ============================================================================
;; Data
;; ============================================================================
section .rodata

cell_name_str: db "cell", 0

align 8
section .text

;; ============================================================================
;; cell_getattr(rdi = a cell, rsi = the name) -> rax = Value, owned, or 0
;;
;; `cell_contents`, the one attribute a cell has beyond object's: the value
;; the closure sees.  attrs and jsonschema read it at import time, and attrs
;; writes it too -- that is how it points a method's __class__ cell at the
;; class it rebuilt.  An empty cell is a ValueError, as in CPython: 0 with it
;; pending.  Any other name answers 0 with nothing pending and the generic
;; lookup takes over.
;; Fails: 0?
;; ============================================================================
DEF_FUNC cell_getattr
    push rdi
    sub rsp, 8
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel cell_contents_cstr]
    call str_data_cmp
    add rsp, 8
    pop rdi
    test eax, eax
    jnz .cga_other
    OBJ_LOCK rdi
    mov rax, [rdi + PyCellObject.ob_ref]
    test rax, rax
    jz .cga_unlock_empty
    INCREF_V rax, rcx
    OBJ_UNLOCK rdi
    leave
    ret
.cga_unlock_empty:
    OBJ_UNLOCK rdi
.cga_empty:
    SET_EXC exc_ValueError_type, "Cell is empty"
    leave
    ret
.cga_other:
    xor eax, eax
    leave
    ret
END_FUNC cell_getattr

;; ============================================================================
;; cell_setattr(rdi = a cell, rsi = the name, rdx = the Value, 0 to delete)
;;   -> rax = 0, or -1 with the AttributeError pending
;; Fails: -1
;;
;; `cell_contents` takes any value, and a delete empties the cell.  Anything
;; else is CPython's AttributeError for an object with no such attribute.
;; ============================================================================
CSA_CELL  equ 8
CSA_NAME  equ 16
CSA_VAL   equ 24
CSA_FRAME equ 32
DEF_FUNC_LOCAL cell_setattr, CSA_FRAME
    mov [rbp - CSA_CELL], rdi
    mov [rbp - CSA_NAME], rsi
    mov [rbp - CSA_VAL], rdx
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel cell_contents_cstr]
    call str_data_cmp
    test eax, eax
    jnz .csa_other
    ; Store first, release second: old and new may be the same object.
    mov rax, [rbp - CSA_VAL]
    INCREF_V rax, rcx
    mov rcx, [rbp - CSA_CELL]
    OBJ_LOCK rcx
    mov rdi, [rcx + PyCellObject.ob_ref]
    mov [rcx + PyCellObject.ob_ref], rax
    OBJ_UNLOCK rcx
    XDECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
.csa_other:
    mov rdi, [rbp - CSA_CELL]
    mov rsi, [rbp - CSA_NAME]
    call set_no_attribute_store
    mov rax, -1
    leave
    ret
END_FUNC cell_setattr

;; ============================================================================
;; cell_richcompare(rdi = a, rsi = b, edx = op) -> rax = bool Value or 0
;;
;; Compares two cell objects by their contents; an empty cell orders below any
;; non-empty cell (matching CPython's Objects/cellobject.c:cell_richcompare).
;; Returns 0 (NotImplemented) if either operand is not a cell.
;; Fails: 0?
;; ============================================================================
CRC_OP    equ 8
CRC_A     equ 16
CRC_B     equ 24
CRC_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL cell_richcompare, CRC_FRAME
    mov [rbp - CRC_OP], rdx
    V_TEST_PTR rdi, rax
    ja .crc_notimpl
    V_TEST_PTR rsi, rax
    ja .crc_notimpl
    lea rcx, [rel cell_type]
    cmp [rdi + PyObject.ob_type], rcx
    jne .crc_notimpl
    cmp [rsi + PyObject.ob_type], rcx
    jne .crc_notimpl

    ; Read both contents under lock (or direct read, pinning owned refs).
    mov rax, [rdi + PyCellObject.ob_ref]
    mov rcx, [rsi + PyCellObject.ob_ref]
    test rax, rax
    jz .crc_a_empty
    test rcx, rcx
    jz .crc_b_empty

    ; Both non-empty: pin refs across obj_richcompare.
    mov [rbp - CRC_A], rax
    mov [rbp - CRC_B], rcx
    INCREF_V rax, r8
    mov rdi, rcx
    INCREF_V rdi, r8
    mov rdi, [rbp - CRC_A]
    mov rsi, [rbp - CRC_B]
    mov edx, [rbp - CRC_OP]
    extern obj_richcompare
    call obj_richcompare        ; err: 0 returned after decrefs
    push rax
    sub rsp, 8
    mov rdi, [rbp - CRC_A]
    DECREF_V rdi, r8
    mov rdi, [rbp - CRC_B]
    DECREF_V rdi, r8
    add rsp, 8
    pop rax
    leave
    ret

.crc_a_empty:
    test rcx, rcx
    jz .crc_both_empty
    ; empty < non-empty: True for LT(0), LE(1), NE(3); False for EQ(2), GT(4), GE(5)
    mov eax, [rbp - CRC_OP]
    cmp eax, PY_LT
    je .crc_true
    cmp eax, PY_LE
    je .crc_true
    cmp eax, PY_NE
    je .crc_true
    jmp .crc_false

.crc_b_empty:
    ; non-empty > empty: True for NE(3), GT(4), GE(5); False for LT(0), LE(1), EQ(2)
    mov eax, [rbp - CRC_OP]
    cmp eax, PY_NE
    je .crc_true
    cmp eax, PY_GT
    je .crc_true
    cmp eax, PY_GE
    je .crc_true
    jmp .crc_false

.crc_both_empty:
    ; empty == empty: True for LE(1), EQ(2), GE(5); False for LT(0), NE(3), GT(4)
    mov eax, [rbp - CRC_OP]
    cmp eax, PY_LE
    je .crc_true
    cmp eax, PY_EQ
    je .crc_true
    cmp eax, PY_GE
    je .crc_true
.crc_false:
    extern bool_false, bool_true
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.crc_true:
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.crc_notimpl:
    xor eax, eax
    leave
    ret
END_FUNC cell_richcompare

section .rodata
cell_contents_cstr: db "cell_contents", 0
section .data

align 8
global cell_type
cell_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type              ; ob_type
    dq cell_name_str          ; tp_name
    dq PyCellObject_size      ; tp_basicsize
    dq cell_dealloc           ; tp_dealloc
    dq cell_repr              ; tp_repr
    dq cell_repr              ; tp_str
    dq hash_not_implemented                      ; tp_hash
    dq 0                      ; tp_call
    dq cell_getattr           ; tp_getattr
    dq cell_setattr           ; tp_setattr
    dq cell_richcompare       ; tp_richcompare
    dq 0                      ; tp_iter
    dq 0                      ; tp_iternext
    dq 0                      ; tp_init
    dq cell_construct         ; tp_new
    dq 0                      ; tp_as_number
    dq 0                      ; tp_as_sequence
    dq 0                      ; tp_as_mapping
    dq 0                      ; tp_base
    dq 0                      ; tp_dict
    dq 0                      ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL  ; tp_flags
    dq 0                      ; tp_bases
    dq cell_traverse                        ; tp_traverse
    dq cell_clear                        ; tp_clear
    dq 0       ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .text

;; ============================================================================
;; GC traverse and clear.  These lived in gc.asm, which left the collector
;; holding the reference graph of every type in the system; a type's own
;; file is the only place that knows which of its fields are owned.
;; ============================================================================

;; ============================================================================
;; func_traverse(rdi = PyFuncObject*, r14 = visitproc) -> void
;; ============================================================================
DEF_FUNC_LOCAL func_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyFuncObject.func_code]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFuncObject.func_globals]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFuncObject.func_name]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFuncObject.func_defaults]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFuncObject.func_closure]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFuncObject.func_kwdefaults]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFuncObject.func_dict]
    VISIT_PTR rdi
    mov rax, [rbx + PyFuncObject.func_qualname]
    VISIT_V rax, rcx
    mov rax, [rbx + PyFuncObject.func_doc]
    VISIT_V rax, rcx
    mov rdi, [rbx + PyFuncObject.func_annotations]
    VISIT_PTR rdi
    mov rax, [rbx + PyFuncObject.func_module]
    VISIT_V rax, rcx
    mov rdi, [rbx + PyFuncObject.func_type_params]
    VISIT_PTR rdi
    mov rax, [rbx + PyFuncObject.func_builtins]
    VISIT_V rax, rcx

    pop rbx
    leave
    ret
END_FUNC func_traverse

;; ============================================================================
;; func_clear(rdi = PyFuncObject*) -> void
;; ============================================================================
DEF_FUNC func_clear, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; NULL out closure, defaults, kwdefaults, func_dict — XDECREF each
    mov rdi, [rbx + PyFuncObject.func_closure]
    mov qword [rbx + PyFuncObject.func_closure], 0
    test rdi, rdi
    jz .no_clos
    call obj_decref
.no_clos:
    mov rdi, [rbx + PyFuncObject.func_defaults]
    mov qword [rbx + PyFuncObject.func_defaults], 0
    test rdi, rdi
    jz .no_defs
    call obj_decref
.no_defs:
    mov rdi, [rbx + PyFuncObject.func_kwdefaults]
    mov qword [rbx + PyFuncObject.func_kwdefaults], 0
    test rdi, rdi
    jz .no_kwd
    call obj_decref
.no_kwd:
    mov rdi, [rbx + PyFuncObject.func_dict]
    mov qword [rbx + PyFuncObject.func_dict], 0
    test rdi, rdi
    jz .no_fdict
    call obj_decref
.no_fdict:
    mov rdi, [rbx + PyFuncObject.func_qualname]
    ; Replace with an empty string (matching CPython's func_clear) so repr()
    ; on a cleared function renders "<function  at 0x...>" safely.
    push rdi
    sub rsp, 8
    CSTRING rdi, ""
    call str_from_cstr
    mov [rbx + PyFuncObject.func_qualname], rax
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .no_fqual
    DECREF_V rdi, rcx
.no_fqual:
    mov rdi, [rbx + PyFuncObject.func_doc]
    mov qword [rbx + PyFuncObject.func_doc], 0
    test rdi, rdi
    jz .no_fdoc
    DECREF_V rdi, rcx
.no_fdoc:
    mov rdi, [rbx + PyFuncObject.func_annotations]
    mov qword [rbx + PyFuncObject.func_annotations], 0
    test rdi, rdi
    jz .no_fannos
    call obj_decref
.no_fannos:
    mov rdi, [rbx + PyFuncObject.func_module]
    mov qword [rbx + PyFuncObject.func_module], 0
    test rdi, rdi
    jz .no_fmodule
    DECREF_V rdi, rcx
.no_fmodule:
    mov rdi, [rbx + PyFuncObject.func_type_params]
    mov qword [rbx + PyFuncObject.func_type_params], 0
    test rdi, rdi
    jz .no_ftparams
    call obj_decref
.no_ftparams:
    mov rdi, [rbx + PyFuncObject.func_builtins]
    mov qword [rbx + PyFuncObject.func_builtins], 0
    mov dword [rbx + PyFuncObject.func_ns_flags], 0
    test rdi, rdi
    jz .no_fbuiltins
    DECREF_V rdi, rcx
.no_fbuiltins:

    pop rbx
    leave
    ret
END_FUNC func_clear

;; ============================================================================
;; cell_traverse(rdi = PyCellObject*, r14 = visitproc) -> void
;; ============================================================================
DEF_FUNC_LOCAL cell_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyCellObject.ob_ref]
    VISIT_V rdi, rsi

    pop rbx
    leave
    ret
END_FUNC cell_traverse

;; ============================================================================
;; cell_clear(rdi = PyCellObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL cell_clear, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyCellObject.ob_ref]
    mov qword [rbx + PyCellObject.ob_ref], 0
    DECREF_V rdi, rsi

    pop rbx
    leave
    ret
END_FUNC cell_clear
