; ic_guards.inc - Parameterized inline-cache guard macros shared across
; S0/S1 and ST/MT handlers (load_ic.asm, stack_s1.asm, stack_s1_spec.asm).

%ifndef IC_GUARDS_INC
%define IC_GUARDS_INC

; IC_GUARD_GLOBALS_KEYS_VER is_mt, fail_label
; Validates that r12->globals has the exact 47-bit dk_keys_version cached at
; CACHE[+4..+7] (low 32) and CACHE[+0..+1] (high 15 | 0x8000).
; Preserves rcx (oparg) and r14 (S1 TOS). Clobbers rax, rdi.
%macro IC_GUARD_GLOBALS_KEYS_VER 2
    mov rdi, [r12 + PyFrame.globals]
%if %1
%ifdef HELGRIND
    lea rax, [rdi + PyDictObject.dk_keys_version]
    HG_DISABLE_CHECKING rax, 8
%endif
%endif
    mov rax, [rdi + PyDictObject.dk_keys_version]
    cmp eax, dword [rbx + 4]
    jne %2
    shr rax, 32
    or eax, 0x8000              ; not `or ax`: imm16 under 0x66 is a length-
                                ; changing prefix, a decoder stall; the
                                ; compare reads only the low 16 bits anyway
    cmp ax, word [rbx]
    jne %2
%endmacro

; IC_GUARD_GLOBAL_ENTRY dict_field, is_mt, fail_label
; Validates the cached dense entry index at CACHE[+2] in [r12 + dict_field]
; against co_names[ecx >> 1] and loads the non-NULL value into rax.
; Preserves rcx (oparg) and r14 (S1 TOS). Clobbers rax, rdx, rsi, rdi.
%macro IC_GUARD_GLOBAL_ENTRY 3
    mov rdi, [r12 + %1]
%if %2
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je %3
%ifdef HELGRIND
    HG_HAPPENS_AFTER rdi
    lea rax, [rdi + PyDictObject.dk_nentries]
    HG_DISABLE_CHECKING rax, 16
%endif
%endif
    movzx eax, word [rbx + 2]
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae %3
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax
    mov edx, ecx
    shr edx, 1
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx * 8]
    cmp [rdi + DictEntry.key], rsi
    jne %3
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz %3
%endmacro

; IC_LOAD_GLOBAL_BODY is_builtin, is_s1
; Unified body for LOAD_GLOBAL_MODULE (is_builtin=0) and LOAD_GLOBAL_BUILTIN
; (is_builtin=1) in both State 0 (is_s1=0) and State 1 (is_s1=1), covering
; both single-threaded and threaded (asymmetric-RCU) paths from one source.
%macro IC_LOAD_GLOBAL_BODY 2
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne %%deopt_mt
%else
    jne %%mt
%endif
    test dword [r12 + PyFrame.ns_flags], FRAME_NS_EXACT_DICTS
    jz %%deopt
%if %1
    IC_GUARD_GLOBALS_KEYS_VER 0, %%deopt
    IC_GUARD_GLOBAL_ENTRY PyFrame.builtins, 0, %%deopt
%else
    IC_GUARD_GLOBAL_ENTRY PyFrame.globals, 0, %%deopt
%endif
%if %2
    VPUSH r14
%endif
    test ecx, 1
    jz %%no_null
    VPUSH_NULL
%%no_null:
    mov r14, rax
    INCREF_V_VM r14, rdx
    add rbx, 8
    DISPATCH_S1

%ifndef NO_THREADED_IC
%%mt:
    IC_READ_LOCK_VM
    test dword [r12 + PyFrame.ns_flags], FRAME_NS_EXACT_DICTS
    jz %%mt_deopt
%if %1
    IC_GUARD_GLOBALS_KEYS_VER 1, %%mt_deopt
    IC_GUARD_GLOBAL_ENTRY PyFrame.builtins, 1, %%mt_deopt
%else
    IC_GUARD_GLOBAL_ENTRY PyFrame.globals, 1, %%mt_deopt
%endif
    INCREF_V_VM rax, rdx
    IC_READ_UNLOCK_VM
%if %2
    VPUSH r14
%endif
    test ecx, 1
    jz %%mt_no_null
    VPUSH_NULL
%%mt_no_null:
    mov r14, rax
    add rbx, 8
    DISPATCH_S1
%%mt_deopt:
    IC_READ_UNLOCK_VM
    jmp %%deopt_mt
%endif

%%deopt:
    mov word [rbx], 0
%%deopt_mt:
%if %2
    VPUSH r14
%endif
    mov byte [rbx - 2], 116
    jmp op_load_global
%endmacro

; IC_GUARD_INST_DICT_ENTRY name_shift, fail_label
; Validates cached dense index at CACHE[+4] in instance dict rsi against
; co_names[ecx >> name_shift], leaving entry pointer in rdx and non-NULL
; value in rax. Preserves rcx, rdi, rsi, r14. Clobbers rax, rdx, r8, r9, r10.
;
; An index with IC_INDEX_IN_KEYS is one into the type's InstKeys.  It is tried
; on a dict too: the dict that replaced an InstValues block has the same order.
%macro IC_GUARD_INST_DICT_ENTRY 2
    movzx r8d, word [rbx + 4]
    and r8d, ~IC_INDEX_IN_KEYS
    cmp r8, [rsi + PyDictObject.dk_nentries]
    jae %2
    mov rdx, [rsi + PyDictObject.entries]
    imul r8, r8, DICT_ENTRY_SIZE
    add rdx, r8
    mov r9d, ecx
%if %1
    shr r9d, %1
%endif
    shl r9d, 3
    LOAD_CO_NAMES r10
    mov r9, [r10 + r9]
    cmp r9, [rdx + DictEntry.key]
    jne %2
    mov rax, [rdx + DictEntry.value]
    test rax, rax
    jz %2
%endmacro

; IC_GUARD_INST_VALUE fail_label
; Loads into rax the value at the index in CACHE[+4] of the InstValues block
; rsi (tagged).  The type version in the cache makes the index good for the
; name.  Leaves the index in r8.  Clobbers rax, r8.
%macro IC_GUARD_INST_VALUE 1
    movzx r8d, word [rbx + 4]
    btr r8d, 15
    jnc %1
    cmp r8d, [rsi - INST_VALUES_TAG + InstValues.count]
    jae %1
    mov rax, [rsi - INST_VALUES_TAG + InstValues.values + r8*8]
%endmacro

; IC_PROBE_NO_SHADOW ok_label, fail_label
; Probes non-empty instance dict in rax for co_names[ecx >> 1] (up to 4 steps);
; jumps to ok_label if proven absent (DICT_IX_EMPTY reached with no matching
; hash), or fail_label if shadowed/uncertain. Preserves rax, rcx, rdi.
; Clobbers rdx, rsi, r8, r9, r10, r11, r14.
%macro IC_PROBE_NO_SHADOW 2
    LOAD_CO_NAMES rdx
    mov esi, ecx
    shr esi, 1
    mov rdx, [rdx + rsi*8]
    mov r8, [rdx + PyStrObject.ob_hash]
    cmp r8, -1
    je %2
    mov r11, [rax + PyDictObject.dk_indices]
    test r11, r11
    jz %2
    mov r9, [rax + PyDictObject.capacity]
    test r9, r9
    jz %2
    dec r9
    mov rdx, r8
    mov r10, r8
    and r10, r9
    mov r14d, 4
%%probe:
    mov rsi, [r11 + r10*8]
    cmp rsi, DICT_IX_EMPTY
    je %1
    cmp rsi, DICT_IX_DUMMY
    je %%next
    imul rsi, rsi, DICT_ENTRY_SIZE
    add rsi, [rax + PyDictObject.entries]
    cmp r8, [rsi + DictEntry.hash]
    je %2
%%next:
    dec r14d
    jz %2
    DICT_PROBE_NEXT r10, rdx, r9
    jmp %%probe
%endmacro

; IC_GUARD_PROPERTY_GETTER fail_label
; Validates cached property getter at CACHE[+4] is a plain 1-arg non-suspending
; Python function, leaving func in rsi and code in rax. Preserves rcx, rdi.
%macro IC_GUARD_PROPERTY_GETTER 1
    mov rsi, [rbx + 4]
    lea rax, [rel func_type]
    cmp [rsi + PyObject.ob_type], rax
    jne %1
    mov rax, [rsi + PyFuncObject.func_code]
    cmp dword [rax + PyCodeObject.co_argcount], 1
    jne %1
    cmp dword [rax + PyCodeObject.co_kwonlyargcount], 0
    jne %1
    test dword [rax + PyCodeObject.co_flags], \
         CO_VARARGS | CO_VARKEYWORDS | CO_GENERATOR | CO_COROUTINE | \
         CO_ASYNC_GENERATOR
    jnz %1
%endmacro

; IC_GUARD_DICT_TRACKED fail_label
; Ensures instance dict rsi is GC-tracked (or private-inline), or the value
; being stored ([r13 - 16]) is an immediate that cannot form a cycle.
; Preserves rcx, rdx, rdi, rsi. Clobbers rax, r9.
%macro IC_GUARD_DICT_TRACKED 1
    cmp qword [rsi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne %%tracked
    test dword [rsi + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    jnz %%tracked
    mov rax, [r13 - 16]
    V_TEST_PTR rax, r9
    jbe %1
%%tracked:
%endmacro

; STR_EQ_CHECK left_reg, right_reg, eq_label, ne_label
; Exact byte-equality test for two verified PyStrObject* pointers.
; Preserves left_reg, right_reg, r9, and VM regs; clobbers rax, rcx, rsi, r8.
%macro STR_EQ_CHECK 4
    cmp %1, %2
    je %3
    mov rcx, [%1 + PyStrObject.ob_size]
    cmp rcx, [%2 + PyStrObject.ob_size]
    jne %4
    test rcx, rcx
    jz %3
    cmp rcx, 8
    jb %%under8
    cmp rcx, 16
    ja %%long
    mov rax, [%1 + PyStrObject.data]
    cmp rax, [%2 + PyStrObject.data]
    jne %4
    mov rax, [%1 + PyStrObject.data + rcx - 8]
    cmp rax, [%2 + PyStrObject.data + rcx - 8]
    je %3
    jmp %4
%%under8:
    cmp rcx, 4
    jb %%under4
    mov eax, [%1 + PyStrObject.data]
    cmp eax, [%2 + PyStrObject.data]
    jne %4
    mov eax, [%1 + PyStrObject.data + rcx - 4]
    cmp eax, [%2 + PyStrObject.data + rcx - 4]
    je %3
    jmp %4
%%under4:
    xor eax, eax
%%byte_loop:
    mov r8b, [%1 + PyStrObject.data + rax]
    cmp r8b, [%2 + PyStrObject.data + rax]
    jne %4
    inc eax
    cmp rax, rcx
    jb %%byte_loop
    jmp %3
%%long:
    ; Reject quickly when both hashes are cached and differ.
    mov rax, [%1 + PyStrObject.ob_hash]
    mov r8, [%2 + PyStrObject.ob_hash]
    cmp rax, r8
    je %%long_bytes
    cmp rax, -1
    je %%long_bytes
    cmp r8, -1
    jne %4
%%long_bytes:
    xor esi, esi
    lea r8, [rcx - 8]
%%qword_loop:
    mov rax, [%1 + PyStrObject.data + rsi]
    cmp rax, [%2 + PyStrObject.data + rsi]
    jne %4
    add rsi, 8
    cmp rsi, r8
    jb %%qword_loop
    mov rax, [%1 + PyStrObject.data + rcx - 8]
    cmp rax, [%2 + PyStrObject.data + rcx - 8]
    je %3
    jmp %4
%endmacro

%endif ; IC_GUARDS_INC
