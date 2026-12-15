; lsprof.asm - native `_lsprof` module (CPython Modules/_lsprof.c).
;
; Implements the deterministic profiler backing cProfile on top of PEP 669
; sys.monitoring (PROFILER_ID = 2):
;   - `_lsprof.Profiler(timer=None, timeunit=0.0, subcalls=True, builtins=True)`
;     subclassable GC type with enable, disable, clear, getstats, and the four
;     monitoring callbacks (_pystart_callback, _pyreturn_callback,
;     _ccall_callback, _creturn_callback).
;   - `_lsprof.profiler_entry` (6-field structseq)
;   - `_lsprof.profiler_subentry` (5-field structseq)

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"


extern add_method_to_dict_checked
extern ap_free
extern ap_malloc
extern builtin_func_type
extern clock_gettime
extern dict_new
extern dict_set_str
extern exc_MemoryError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern int_to_i64
extern int_type
extern list_append
extern list_new
extern math_bind_kw_named
extern math_to_double
extern method_descriptor_type
extern module_new
extern mon_free_tool_id_fn
extern mon_missing_obj
extern mon_register_callback_fn
extern mon_set_events_fn
extern mon_use_tool_id_fn
extern obj_call_n
extern obj_decref
extern obj_getattr_raw
extern obj_is_true
extern obj_repr
extern rbt_append_cstr
extern set_exception
extern snprintf
extern str_from_cstr_heap
extern structseq_dealloc
extern structseq_getattr
extern structseq_init_type
extern structseq_new
extern structseq_repr
extern traceback_print_unraisable
extern type_lookup_cached
extern type_stamp_methods
extern type_type

; Profiler flags (matching CPython Modules/_lsprof.c)
POF_ENABLED     equ 0x001
POF_SUBCALLS    equ 0x002
POF_BUILTINS    equ 0x004
POF_EXT_TIMER   equ 0x008
POF_NOMEMORY    equ 0x100

LSPROF_TOOL_ID  equ 2                   ; sys.monitoring.PROFILER_ID
CLOCK_MONOTONIC equ 1

; Rotating tree node header (shared by ProfilerEntry and ProfilerSubEntry)
struc RTreeNode
    .key:           resq 1  ; +0
    .left:          resq 1  ; +8
    .right:         resq 1  ; +16
endstruc

struc ProfilerEntry
    .key:           resq 1  ; +0   void* (PyCodeObject* or canonical PyBuiltinObject*)
    .left:          resq 1  ; +8   RTreeNode*
    .right:         resq 1  ; +16  RTreeNode*
    .userObj:       resq 1  ; +24  owned PyObject* (PyCodeObject* or str)
    .tt:            resq 1  ; +32  int64 total time
    .it:            resq 1  ; +40  int64 inline time
    .callcount:     resq 1  ; +48  int64 call count
    .reccallcount:  resq 1  ; +56  int64 recursive call count
    .recursionLevel:resq 1  ; +64  int64 current recursion depth
    .calls:         resq 1  ; +72  ProfilerSubEntry* root
endstruc

struc ProfilerSubEntry
    .key:           resq 1  ; +0   ProfilerEntry* callee
    .left:          resq 1  ; +8   RTreeNode*
    .right:         resq 1  ; +16  RTreeNode*
    .tt:            resq 1  ; +24  int64 total time
    .it:            resq 1  ; +32  int64 inline time
    .callcount:     resq 1  ; +40  int64 call count
    .reccallcount:  resq 1  ; +48  int64 recursive call count
    .recursionLevel:resq 1  ; +56  int64 current recursion depth
endstruc

struc ProfilerContext
    .t0:            resq 1  ; +0   int64 start timestamp
    .subt:          resq 1  ; +8   int64 accumulated subcall time
    .previous:      resq 1  ; +16  ProfilerContext* caller or freelist next
    .ctxEntry:      resq 1  ; +24  ProfilerEntry*
endstruc

struc PyProfilerObject
    OB_HEAD
    .entries:           resq 1  ; +24  ProfilerEntry* root
    .current_ctx:       resq 1  ; +32  ProfilerContext*
    .freelist_ctx:      resq 1  ; +40  ProfilerContext*
    .flags:             resq 1  ; +48  POF_* bitmask
    .external_timer:    resq 1  ; +56  owned Value or 0
    .external_unit:     resq 1  ; +64  double (IEEE-754 bits)
    .tool_id:           resq 1  ; +72  int64 (PROFILER_ID = 2)
endstruc

; Collector context passed to rtree_enum during getstats()
struc StatsCollector
    .list:          resq 1  ; +0   PyListObject* of profiler_entry
    .sublist:       resq 1  ; +8   PyListObject* of profiler_subentry or None
    .factor:        resq 1  ; +16  double scale factor
endstruc

section .data
align 8
lsprof_rand_val:    dd 1
lsprof_rand_stream: dd 0

section .text

;; ============================================================================
;; lsprof_randombits(edi = nbits) -> eax = nbits pseudo-random bits
;; ============================================================================
DEF_FUNC_BARE_LOCAL lsprof_randombits
    mov ecx, edi
    mov edx, 1
    shl edx, cl
    mov eax, [rel lsprof_rand_stream]
    cmp eax, edx
    jae .rb_have
    mov eax, [rel lsprof_rand_val]
    imul eax, eax, 1082527
    mov [rel lsprof_rand_val], eax
.rb_have:
    dec edx                             ; mask = (1 << bits) - 1
    mov r8d, eax
    and r8d, edx
    shr eax, cl
    mov [rel lsprof_rand_stream], eax
    mov eax, r8d
    ret
END_FUNC lsprof_randombits

;; ============================================================================
;; rtree_add(rdi = RTreeNode **root, rsi = RTreeNode *node) -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL rtree_add
    mov rdx, [rsi + RTreeNode.key]
.ra_loop:
    mov rax, [rdi]
    test rax, rax
    jz .ra_insert
    cmp rdx, [rax + RTreeNode.key]
    jb .ra_left
    lea rdi, [rax + RTreeNode.right]
    jmp .ra_loop
.ra_left:
    lea rdi, [rax + RTreeNode.left]
    jmp .ra_loop
.ra_insert:
    mov qword [rsi + RTreeNode.left], 0
    mov qword [rsi + RTreeNode.right], 0
    mov [rdi], rsi
    ret
END_FUNC rtree_add

;; ============================================================================
;; rtree_get(rdi = RTreeNode **root, rsi = void *key) -> rax = RTreeNode* or 0
;; ============================================================================
DEF_FUNC_LOCAL rtree_get, 0             ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi                        ; root ptr
    mov r12, rsi                        ; key
    mov edi, 3
    call lsprof_randombits
    cmp eax, 4
    je .rg_rebalance
    ; Fast path: no rebalancing
    mov rax, [rbx]
.rg_fast:
    test rax, rax
    jz .rg_done
    cmp r12, [rax + RTreeNode.key]
    je .rg_done
    jb .rg_fast_l
    mov rax, [rax + RTreeNode.right]
    jmp .rg_fast
.rg_fast_l:
    mov rax, [rax + RTreeNode.left]
    jmp .rg_fast

.rg_rebalance:
    mov rax, [rbx]                      ; node
    test rax, rax
    jz .rg_done
.rg_reb_loop:
    cmp r12, [rax + RTreeNode.key]
    je .rg_done
    push rax
    sub rsp, 8
    mov edi, 1
    call lsprof_randombits
    mov ecx, eax                        ; rotate = (eax == 0)
    add rsp, 8
    pop rax
    cmp r12, [rax + RTreeNode.key]
    jb .rg_reb_left
    mov rdx, [rax + RTreeNode.right]
    test rdx, rdx
    jz .rg_not_found
    test ecx, ecx
    jnz .rg_reb_right_norot
    mov r8, [rdx + RTreeNode.left]
    mov [rax + RTreeNode.right], r8
    mov [rdx + RTreeNode.left], rax
    mov [rbx], rdx
    jmp .rg_reb_next
.rg_reb_right_norot:
    lea rbx, [rax + RTreeNode.right]
    jmp .rg_reb_next
.rg_reb_left:
    mov rdx, [rax + RTreeNode.left]
    test rdx, rdx
    jz .rg_not_found
    test ecx, ecx
    jnz .rg_reb_left_norot
    mov r8, [rdx + RTreeNode.right]
    mov [rax + RTreeNode.left], r8
    mov [rdx + RTreeNode.right], rax
    mov [rbx], rdx
    jmp .rg_reb_next
.rg_reb_left_norot:
    lea rbx, [rax + RTreeNode.left]
.rg_reb_next:
    mov rax, rdx
    jmp .rg_reb_loop

.rg_not_found:
    xor eax, eax
.rg_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC rtree_get

;; ============================================================================
;; rtree_enum(rdi = RTreeNode *root, rsi = enumfn(node, arg) -> int, rdx = arg)
;;   -> eax = 0 or first non-zero enumfn return
;; Safe if enumfn frees node (reads root->right before calling enumfn).
;; ============================================================================
RTE_FN    equ 8
RTE_ARG   equ 16
RTE_FSIZE equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rtree_enum, RTE_FSIZE
    push rbx
    push r12
    mov rbx, rdi                        ; root
    mov [rbp - RTE_FN], rsi
    mov [rbp - RTE_ARG], rdx
.rte_loop:
    test rbx, rbx
    jz .rte_ok
    mov rdi, [rbx + RTreeNode.left]
    test rdi, rdi
    jz .rte_self
    mov rsi, [rbp - RTE_FN]
    mov rdx, [rbp - RTE_ARG]
    call rtree_enum
    test eax, eax
    jnz .rte_ret
.rte_self:
    mov r12, [rbx + RTreeNode.right]    ; save right BEFORE enumfn may free rbx
    mov rdi, rbx
    mov rsi, [rbp - RTE_ARG]
    mov rax, [rbp - RTE_FN]
    call rax
    test eax, eax
    jnz .rte_ret
    mov rbx, r12
    jmp .rte_loop
.rte_ok:
    xor eax, eax
.rte_ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC rtree_enum

;; ============================================================================
;; lsprof_free_subentry(rdi = ProfilerSubEntry*, rsi = unused) -> eax = 0
;; ============================================================================
DEF_FUNC_LOCAL lsprof_free_subentry
    call ap_free
    xor eax, eax
    leave
    ret
END_FUNC lsprof_free_subentry

;; ============================================================================
;; lsprof_free_entry(rdi = ProfilerEntry*, rsi = unused) -> eax = 0
;; ============================================================================
DEF_FUNC_LOCAL lsprof_free_entry, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + ProfilerEntry.calls]
    lea rsi, [rel lsprof_free_subentry]
    xor edx, edx
    call rtree_enum
    mov rdi, [rbx + ProfilerEntry.userObj]
    XDECREF_V rdi, rcx
    mov rdi, rbx
    call ap_free
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC lsprof_free_entry

;; ============================================================================
;; lsprof_clear_entries(rdi = PyProfilerObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL lsprof_clear_entries, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyProfilerObject.entries]
    mov qword [rbx + PyProfilerObject.entries], 0
    lea rsi, [rel lsprof_free_entry]
    xor edx, edx
    call rtree_enum

    ; Free any remaining current context chain
.lce_cur:
    mov rdi, [rbx + PyProfilerObject.current_ctx]
    test rdi, rdi
    jz .lce_fl
    mov rax, [rdi + ProfilerContext.previous]
    mov [rbx + PyProfilerObject.current_ctx], rax
    call ap_free
    jmp .lce_cur

.lce_fl:
    mov rdi, [rbx + PyProfilerObject.freelist_ctx]
    test rdi, rdi
    jz .lce_done
    mov rax, [rdi + ProfilerContext.previous]
    mov [rbx + PyProfilerObject.freelist_ctx], rax
    call ap_free
    jmp .lce_fl

.lce_done:
    pop rbx
    leave
    ret
END_FUNC lsprof_clear_entries

;; ============================================================================
;; lsprof_report_timer_err(rdi = PyProfilerObject*) -> void
;; Reports pending exception via sys.unraisablehook against external_timer.
;; ============================================================================
DEF_FUNC_LOCAL lsprof_report_timer_err, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .lrte_done
    mov qword [gs:ThreadState.current_exception], 0
    push rdi
    sub rsp, 8
    mov rsi, [rbx + PyProfilerObject.external_timer]
    call traceback_print_unraisable
    add rsp, 8
    pop rdi
    call obj_decref
.lrte_done:
    pop rbx
    leave
    ret
END_FUNC lsprof_report_timer_err

;; ============================================================================
;; lsprof_call_timer(rdi = PyProfilerObject*) -> rax = int64 timestamp
;; ============================================================================
LCT_TS    equ 16                        ; struct timespec (16 bytes)
LCT_VAL   equ 24                        ; external timer return Value
LCT_FSIZE equ 32                        ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL lsprof_call_timer, LCT_FSIZE
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyProfilerObject.external_timer]
    test r12, r12
    jnz .lct_external

    ; Default monotonic clock in nanoseconds
    mov edi, CLOCK_MONOTONIC
    lea rsi, [rbp - LCT_TS]
    call clock_gettime
    mov rax, [rbp - LCT_TS]             ; tv_sec
    imul rax, rax, 1000000000
    add rax, [rbp - LCT_TS + 8]         ; + tv_nsec
    pop r12
    pop rbx
    leave
    ret

.lct_external:
    or qword [rbx + PyProfilerObject.flags], POF_EXT_TIMER
    mov rdi, r12
    xor esi, esi
    xor edx, edx
    call obj_call_n                     ; err: 0 reported via unraisable below
    and qword [rbx + PyProfilerObject.flags], ~POF_EXT_TIMER
    test rax, rax
    jz .lct_unraisable
    mov [rbp - LCT_VAL], rax

    ; Check if external_unit > 0.0 -> integer ticks; else -> seconds * 1e9
    movsd xmm0, [rbx + PyProfilerObject.external_unit]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    ja .lct_ticks

    ; Seconds mode: convert to double, multiply by 1e9, floor -> int64
    mov rdi, rax
    call math_to_double                 ; err: >0 ok, 0 sets TypeError, -1 pending -> unraisable
    test eax, eax
    jg .lct_sec_ok
    jl .lct_drop_unraisable
    SET_EXC exc_TypeError_type, "must be real number"
    jmp .lct_drop_unraisable
.lct_sec_ok:
    mulsd xmm0, [rel lsp_1e9]
    ; floor(xmm0) via roundsd imm8=1 (floor) -> cvttsd2si
    roundsd xmm0, xmm0, 1
    cvttsd2si r12, xmm0
    mov rdi, [rbp - LCT_VAL]
    DECREF_V rdi, rcx
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.lct_ticks:
    ; Integer ticks mode (_PyTime_FromNanosecondsObject)
    mov rdi, rax
    V_IS_INT rdi, rcx
    jae .lct_tick_imm
    V_TEST_PTR rdi, rcx
    ja .lct_tick_not_int
    mov rcx, [rdi + PyObject.ob_type]
    IS_TYPE rcx, int_type
    je .lct_tick_int
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz .lct_tick_not_int
.lct_tick_int:
    call int_to_i64
    cmp qword [gs:ThreadState.current_exception], 0
    jne .lct_drop_unraisable
    mov r12, rax
    mov rdi, [rbp - LCT_VAL]
    DECREF_V rdi, rcx
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.lct_tick_imm:
    V_TO_I64 rdi
    mov rax, rdi
    pop r12
    pop rbx
    leave
    ret
.lct_tick_not_int:
    SET_EXC exc_TypeError_type, "an integer is required"
.lct_drop_unraisable:
    mov rdi, [rbp - LCT_VAL]
    DECREF_V rdi, rcx
.lct_unraisable:
    mov rdi, rbx
    call lsprof_report_timer_err
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_call_timer

;; ============================================================================
;; lsprof_normalize_user_obj(rdi = PyObject *obj) -> rax = owned PyObject* or 0
;;
;; Matches CPython Modules/_lsprof.c:normalizeUserObj:
;; - Non-builtin objects (e.g. PyCodeObject): INCREF and return as-is.
;; - Builtin methods (func_owner != 0): return repr of the descriptor on
;;   func_owner (e.g. "<method 'append' of 'list' objects>").
;; - Builtin functions (func_owner == 0): "<built-in method mod.name>" (using
;;   func_module if set, else "builtins").
;; ============================================================================
LNU_OBJ   equ 8
LNU_BUF   equ 528                       ; 512-byte format buffer
LNU_FSIZE equ 528                       ; + 2 pushes = 544, 16-aligned
DEF_FUNC_LOCAL lsprof_normalize_user_obj, LNU_FSIZE
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - LNU_OBJ], rdi

    V_TEST_PTR rdi, rax
    ja .lnu_incref
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, builtin_func_type
    je .lnu_is_builtin
    IS_TYPE rax, method_descriptor_type
    jne .lnu_incref
.lnu_is_builtin:

    ; Builtin function or method descriptor
    mov r12, [rbx + PyBuiltinObject.func_owner]
    test r12, r12
    jz .lnu_mod_func

    ; Method on a type: if unbound descriptor (func_self == 0), repr directly
    cmp qword [rbx + PyBuiltinObject.func_self], 0
    jne .lnu_bound_method
    mov rdi, rbx
    call obj_repr                       ; err: 0 falls back to .lnu_fallback_method
    test rax, rax
    jnz .lnu_ret
    jmp .lnu_fallback_method

.lnu_bound_method:
    ; Look up descriptor on func_owner and repr it (func_name is PyStrObject*)
    mov rsi, [rbx + PyBuiltinObject.func_name]
    test rsi, rsi
    jz .lnu_fallback_method
    mov rdi, r12
    call type_lookup_cached
    test rax, rax
    jz .lnu_fallback_method
    mov rdi, rax
    call obj_repr                       ; err: 0 falls back to .lnu_fallback_method
    test rax, rax
    jnz .lnu_ret

.lnu_fallback_method:
    ; Clear any error from repr and format "<method '%s' of '%s' objects>"
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .lnu_fm_fmt
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.lnu_fm_fmt:
    mov r12, [rbx + PyBuiltinObject.func_owner]
    lea rdi, [rbp - LNU_BUF]
    CSTRING rsi, "<method '"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_name]
    test rsi, rsi
    jz .lnu_fm_unknown_name
    lea rsi, [rsi + PyStrObject.data]
    jmp .lnu_fm_append_name
.lnu_fm_unknown_name:
    CSTRING rsi, "?"
.lnu_fm_append_name:
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' of '"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [r12 + PyTypeObject.tp_name]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' objects>"
    call rbt_append_cstr
    lea rdi, [rbp - LNU_BUF]
    call str_from_cstr_heap
    jmp .lnu_ret

.lnu_mod_func:
    ; Module-level builtin function -> "<built-in method %s.%s>"
    lea rdi, [rbp - LNU_BUF]
    CSTRING rsi, "<built-in method "
    call rbt_append_cstr
    mov rdi, rax
    mov rax, [rbx + PyBuiltinObject.func_module]
    test rax, rax
    jz .lnu_mod_builtins
    lea rsi, [rax + PyStrObject.data]
    jmp .lnu_mod_append
.lnu_mod_builtins:
    CSTRING rsi, "builtins"
.lnu_mod_append:
    call rbt_append_cstr
    mov rdi, rax
    mov byte [rdi], '.'
    inc rdi
    mov rsi, [rbx + PyBuiltinObject.func_name]
    test rsi, rsi
    jz .lnu_mod_unknown_name
    lea rsi, [rsi + PyStrObject.data]
    jmp .lnu_mod_append_name
.lnu_mod_unknown_name:
    CSTRING rsi, "?"
.lnu_mod_append_name:
    call rbt_append_cstr
    mov byte [rax], '>'
    mov byte [rax + 1], 0
    lea rdi, [rbp - LNU_BUF]
    call str_from_cstr_heap
    jmp .lnu_ret

.lnu_incref:
    INCREF_V rbx, rcx
    mov rax, rbx
.lnu_ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_normalize_user_obj

;; ============================================================================
;; lsprof_new_entry(rdi = PyProfilerObject*, rsi = key, rdx = userObj)
;;   -> rax = ProfilerEntry* or 0 (sets POF_NOMEMORY on OOM)
;; ============================================================================
LNE_SELF  equ 8
LNE_KEY   equ 16
LNE_USER  equ 24
LNE_ENTRY equ 32
LNE_FSIZE equ 32                        ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL lsprof_new_entry, LNE_FSIZE
    push rbx
    push r12
    mov [rbp - LNE_SELF], rdi
    mov [rbp - LNE_KEY], rsi
    mov [rbp - LNE_USER], rdx

    mov edi, ProfilerEntry_size
    call ap_malloc
    test rax, rax
    jz .lne_oom
    mov [rbp - LNE_ENTRY], rax

    mov rdi, [rbp - LNE_USER]
    call lsprof_normalize_user_obj
    test rax, rax
    jz .lne_norm_fail

    mov rbx, [rbp - LNE_ENTRY]
    mov rcx, [rbp - LNE_KEY]
    mov [rbx + ProfilerEntry.key], rcx
    mov qword [rbx + ProfilerEntry.left], 0
    mov qword [rbx + ProfilerEntry.right], 0
    mov [rbx + ProfilerEntry.userObj], rax
    mov qword [rbx + ProfilerEntry.tt], 0
    mov qword [rbx + ProfilerEntry.it], 0
    mov qword [rbx + ProfilerEntry.callcount], 0
    mov qword [rbx + ProfilerEntry.reccallcount], 0
    mov qword [rbx + ProfilerEntry.recursionLevel], 0
    mov qword [rbx + ProfilerEntry.calls], 0

    mov r12, [rbp - LNE_SELF]
    lea rdi, [r12 + PyProfilerObject.entries]
    mov rsi, rbx
    call rtree_add
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.lne_norm_fail:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .lne_free
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.lne_free:
    mov rdi, [rbp - LNE_ENTRY]
    call ap_free
.lne_oom:
    mov r12, [rbp - LNE_SELF]
    or qword [r12 + PyProfilerObject.flags], POF_NOMEMORY
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_new_entry

;; ============================================================================
;; lsprof_new_subentry(rdi = PyProfilerObject*, rsi = ProfilerEntry *caller,
;;                     rdx = ProfilerEntry *callee) -> rax = ProfilerSubEntry* or 0
;; ============================================================================
DEF_FUNC_LOCAL lsprof_new_subentry, 8   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, ProfilerSubEntry_size
    call ap_malloc
    test rax, rax
    jz .lns_oom
    mov [rax + ProfilerSubEntry.key], r13
    mov qword [rax + ProfilerSubEntry.left], 0
    mov qword [rax + ProfilerSubEntry.right], 0
    mov qword [rax + ProfilerSubEntry.tt], 0
    mov qword [rax + ProfilerSubEntry.it], 0
    mov qword [rax + ProfilerSubEntry.callcount], 0
    mov qword [rax + ProfilerSubEntry.reccallcount], 0
    mov qword [rax + ProfilerSubEntry.recursionLevel], 0
    push rax
    sub rsp, 8
    lea rdi, [r12 + ProfilerEntry.calls]
    mov rsi, rax
    call rtree_add
    add rsp, 8
    pop rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lns_oom:
    or qword [rbx + PyProfilerObject.flags], POF_NOMEMORY
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_new_subentry

;; ============================================================================
;; lsprof_init_context(rdi = PyProfilerObject*, rsi = ProfilerContext*,
;;                     rdx = ProfilerEntry*) -> void
;; ============================================================================
DEF_FUNC_LOCAL lsprof_init_context, 8   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi                        ; pObj
    mov r12, rsi                        ; ctx
    mov r13, rdx                        ; entry

    mov [r12 + ProfilerContext.ctxEntry], r13
    mov qword [r12 + ProfilerContext.subt], 0
    mov rax, [rbx + PyProfilerObject.current_ctx]
    mov [r12 + ProfilerContext.previous], rax
    mov [rbx + PyProfilerObject.current_ctx], r12
    inc qword [r13 + ProfilerEntry.recursionLevel]

    test qword [rbx + PyProfilerObject.flags], POF_SUBCALLS
    jz .lic_timer
    test rax, rax
    jz .lic_timer
    mov rdi, [rax + ProfilerContext.ctxEntry] ; caller entry
    push rdi
    sub rsp, 8
    lea rdi, [rdi + ProfilerEntry.calls]
    mov rsi, r13
    call rtree_get
    add rsp, 8
    pop rdi
    test rax, rax
    jnz .lic_have_sub
    mov rsi, rdi                        ; caller
    mov rdi, rbx                        ; pObj
    mov rdx, r13                        ; callee
    call lsprof_new_subentry
    test rax, rax
    jz .lic_timer
.lic_have_sub:
    inc qword [rax + ProfilerSubEntry.recursionLevel]

.lic_timer:
    mov rdi, rbx
    call lsprof_call_timer
    mov [r12 + ProfilerContext.t0], rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_init_context

;; ============================================================================
;; lsprof_stop(rdi = PyProfilerObject*, rsi = ProfilerContext*,
;;             rdx = ProfilerEntry*) -> void
;; ============================================================================
LSP_TT    equ 8
LSP_IT    equ 16
LSP_FSIZE equ 24                        ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL lsprof_stop, LSP_FSIZE
    push rbx
    push r12
    push r13
    mov rbx, rdi                        ; pObj
    mov r12, rsi                        ; ctx
    mov r13, rdx                        ; entry

    mov rdi, rbx
    call lsprof_call_timer
    sub rax, [r12 + ProfilerContext.t0] ; tt = now - t0
    mov [rbp - LSP_TT], rax
    mov rcx, rax
    sub rcx, [r12 + ProfilerContext.subt] ; it = tt - subt
    mov [rbp - LSP_IT], rcx

    mov rdx, [r12 + ProfilerContext.previous]
    test rdx, rdx
    jz .ls_no_prev
    add [rdx + ProfilerContext.subt], rax
.ls_no_prev:
    mov [rbx + PyProfilerObject.current_ctx], rdx

    dec qword [r13 + ProfilerEntry.recursionLevel]
    jnz .ls_rec
    add [r13 + ProfilerEntry.tt], rax
    jmp .ls_acc_it
.ls_rec:
    inc qword [r13 + ProfilerEntry.reccallcount]
.ls_acc_it:
    add [r13 + ProfilerEntry.it], rcx
    inc qword [r13 + ProfilerEntry.callcount]

    test qword [rbx + PyProfilerObject.flags], POF_SUBCALLS
    jz .ls_done
    mov rdx, [r12 + ProfilerContext.previous]
    test rdx, rdx
    jz .ls_done
    mov rdi, [rdx + ProfilerContext.ctxEntry]
    lea rdi, [rdi + ProfilerEntry.calls]
    mov rsi, r13
    call rtree_get
    test rax, rax
    jz .ls_done
    mov rcx, [rbp - LSP_TT]
    mov rdx, [rbp - LSP_IT]
    dec qword [rax + ProfilerSubEntry.recursionLevel]
    jnz .ls_sub_rec
    add [rax + ProfilerSubEntry.tt], rcx
    jmp .ls_sub_it
.ls_sub_rec:
    inc qword [rax + ProfilerSubEntry.reccallcount]
.ls_sub_it:
    add [rax + ProfilerSubEntry.it], rdx
    inc qword [rax + ProfilerSubEntry.callcount]

.ls_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_stop

;; ============================================================================
;; lsprof_enter_call(rdi = PyProfilerObject*, rsi = key, rdx = userObj) -> void
;; ============================================================================
LEC_EXC   equ 8
LEC_KEY   equ 16
LEC_USER  equ 24
LEC_FSIZE equ 24                        ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL lsprof_enter_call, LEC_FSIZE
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - LEC_KEY], rsi
    mov [rbp - LEC_USER], rdx

    ; Preserve any pending exception across entry creation / timer
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - LEC_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0

    lea rdi, [rbx + PyProfilerObject.entries]
    mov rsi, [rbp - LEC_KEY]
    call rtree_get
    mov r12, rax                        ; entry
    test r12, r12
    jnz .lec_have_entry
    mov rdi, rbx
    mov rsi, [rbp - LEC_KEY]
    mov rdx, [rbp - LEC_USER]
    call lsprof_new_entry
    mov r12, rax
    test r12, r12
    jz .lec_restore

.lec_have_entry:
    ; Pop ProfilerContext from freelist or malloc a new one
    mov r13, [rbx + PyProfilerObject.freelist_ctx]
    test r13, r13
    jz .lec_alloc_ctx
    mov rax, [r13 + ProfilerContext.previous]
    mov [rbx + PyProfilerObject.freelist_ctx], rax
    jmp .lec_init_ctx
.lec_alloc_ctx:
    mov edi, ProfilerContext_size
    call ap_malloc
    mov r13, rax
    test r13, r13
    jz .lec_oom
.lec_init_ctx:
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r12
    call lsprof_init_context
    jmp .lec_restore

.lec_oom:
    or qword [rbx + PyProfilerObject.flags], POF_NOMEMORY
.lec_restore:
    mov rax, [rbp - LEC_EXC]
    mov [gs:ThreadState.current_exception], rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_enter_call

;; ============================================================================
;; lsprof_leave_call(rdi = PyProfilerObject*, rsi = key) -> void
;; ============================================================================
LLC_EXC   equ 8
LLC_FSIZE equ 8                         ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL lsprof_leave_call, LLC_FSIZE
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rbx + PyProfilerObject.current_ctx]
    test r12, r12
    jz .llc_done

    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - LLC_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0

    lea rdi, [rbx + PyProfilerObject.entries]
    ; rsi = key
    call rtree_get
    test rax, rax
    jz .llc_no_entry
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call lsprof_stop
    jmp .llc_push_fl
.llc_no_entry:
    mov rax, [r12 + ProfilerContext.previous]
    mov [rbx + PyProfilerObject.current_ctx], rax
.llc_push_fl:
    mov rax, [rbx + PyProfilerObject.freelist_ctx]
    mov [r12 + ProfilerContext.previous], rax
    mov [rbx + PyProfilerObject.freelist_ctx], r12

    mov rax, [rbp - LLC_EXC]
    mov [gs:ThreadState.current_exception], rax
.llc_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_leave_call

;; ============================================================================
;; lsprof_flush_unmatched(rdi = PyProfilerObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL lsprof_flush_unmatched, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
.lfu_loop:
    mov r12, [rbx + PyProfilerObject.current_ctx]
    test r12, r12
    jz .lfu_done
    mov rdx, [r12 + ProfilerContext.ctxEntry]
    test rdx, rdx
    jz .lfu_unlink
    mov rdi, rbx
    mov rsi, r12
    call lsprof_stop
    jmp .lfu_free
.lfu_unlink:
    mov rax, [r12 + ProfilerContext.previous]
    mov [rbx + PyProfilerObject.current_ctx], rax
.lfu_free:
    mov rdi, r12
    call ap_free
    jmp .lfu_loop
.lfu_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_flush_unmatched

;; ============================================================================
;; lsprof_pending_exc(rdi = PyProfilerObject*) -> eax = 0 ok / -1 raised
;; ============================================================================
DEF_FUNC_LOCAL lsprof_pending_exc
    test qword [rdi + PyProfilerObject.flags], POF_NOMEMORY
    jz .lpe_ok
    and qword [rdi + PyProfilerObject.flags], ~POF_NOMEMORY
    SET_EXC exc_MemoryError_type, "memory was exhausted while profiling"
    mov eax, -1
    leave
    ret
.lpe_ok:
    xor eax, eax
    leave
    ret
END_FUNC lsprof_pending_exc

;; ============================================================================
;; lsprof_resolve_cfunc(rdi = callable, rsi = arg0)
;;   -> rax = canonical key (0 if not a profileable C callable), rdx = userObj
;; ============================================================================
DEF_FUNC_LOCAL lsprof_resolve_cfunc, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    V_TEST_PTR rdi, rax
    ja .lrc_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, builtin_func_type
    je .lrc_is_builtin
    IS_TYPE rax, method_descriptor_type
    jne .lrc_no
.lrc_is_builtin:

    ; Unbound method descriptor (func_owner != 0 && func_self == 0):
    ; skip when called without self (arg0 is sys.monitoring.MISSING).
    mov rcx, [rbx + PyBuiltinObject.func_owner]
    test rcx, rcx
    jz .lrc_self_key
    cmp qword [rbx + PyBuiltinObject.func_self], 0
    jne .lrc_bound
    CMP_SYM rsi, mon_missing_obj
    je .lrc_no
    jmp .lrc_self_key

.lrc_bound:
    ; Bound builtin method (e.g. a = lst.append; a(1)): canonicalize key to
    ; the descriptor on func_owner->tp_dict (func_name is already PyStrObject*),
    ; while keeping userObj = rbx so lsprof_normalize_user_obj always sees the
    ; PyBuiltinObject and normalizes descriptors (including classmethod_descriptor)
    ; to a descriptive string.
    mov rsi, [rbx + PyBuiltinObject.func_name]
    test rsi, rsi
    jz .lrc_fallback_key
    mov rdi, [rbx + PyBuiltinObject.func_owner]
    call type_lookup_cached
    test rax, rax
    jz .lrc_fallback_key
    mov rdx, rbx
    pop rbx
    leave
    ret

.lrc_fallback_key:
    mov rax, [rbx + PyBuiltinObject.func_ptr]
    xor rax, [rbx + PyBuiltinObject.func_owner]
    mov rdx, rbx
    pop rbx
    leave
    ret

.lrc_self_key:
    mov rax, rbx
    mov rdx, rbx
    pop rbx
    leave
    ret

.lrc_no:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC lsprof_resolve_cfunc

;; ============================================================================
;; Profiler._pystart_callback(self, code, offset) -> None
;; ============================================================================
LCB_ERRBUF equ 64
DEF_FUNC_LOCAL lsprof_method_pystart, LCB_ERRBUF
    NO_KEYWORDS_RET "_pystart_callback() takes no keyword arguments", .fail
    cmp rsi, 3
    jb .bad_arity
    mov rax, [rdi]                      ; self
    mov rdx, [rdi + ARG1]                  ; code
    mov rdi, rax
    mov rsi, rdx
    call lsprof_enter_call
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.bad_arity:
    dec rsi
    lea rdi, [rbp - LCB_ERRBUF]
    mov edx, 60
    mov rcx, rsi
    mov rsi, rdx
    CSTRING rdx, "_pystart_callback expected 2 arguments, got %ld"
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - LCB_ERRBUF]
    call set_exception
.fail:
    xor eax, eax
    leave
    ret
END_FUNC lsprof_method_pystart

;; ============================================================================
;; Profiler._pyreturn_callback(self, code, offset, retval) -> None
;; ============================================================================
DEF_FUNC_LOCAL lsprof_method_pyreturn, LCB_ERRBUF
    NO_KEYWORDS_RET "_pyreturn_callback() takes no keyword arguments", .fail
    cmp rsi, 4
    jb .bad_arity
    mov rax, [rdi]                      ; self
    mov rsi, [rdi + ARG1]                  ; code
    mov rdi, rax
    call lsprof_leave_call
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.bad_arity:
    dec rsi
    lea rdi, [rbp - LCB_ERRBUF]
    mov rcx, rsi
    mov esi, 60
    CSTRING rdx, "_pyreturn_callback expected 3 arguments, got %ld"
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - LCB_ERRBUF]
    call set_exception
.fail:
    xor eax, eax
    leave
    ret
END_FUNC lsprof_method_pyreturn

;; ============================================================================
;; Profiler._ccall_callback(self, code, offset, callable, arg0) -> None
;; ============================================================================
DEF_FUNC_LOCAL lsprof_method_ccall, LCB_ERRBUF ; + 2 pushes = 80, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "_ccall_callback() takes no keyword arguments", .fail
    cmp rsi, 5
    jb .bad_arity
    mov rbx, [rdi]                      ; self
    test qword [rbx + PyProfilerObject.flags], POF_BUILTINS
    jz .ret_none
    mov r12, rdi                        ; save args
    mov rdi, [r12 + ARG3]                 ; callable
    mov rsi, [r12 + ARG4]                 ; arg0
    call lsprof_resolve_cfunc           ; rax = key (or 0), rdx = userObj
    test rax, rax
    jz .ret_none
    mov rdi, rbx
    mov rsi, rax
    ; rdx = userObj
    call lsprof_enter_call
.ret_none:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.bad_arity:
    dec rsi
    lea rdi, [rbp - LCB_ERRBUF]
    mov rcx, rsi
    mov esi, 60
    CSTRING rdx, "_ccall_callback expected 4 arguments, got %ld"
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - LCB_ERRBUF]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_method_ccall

;; ============================================================================
;; Profiler._creturn_callback(self, code, offset, callable, arg0) -> None
;; ============================================================================
DEF_FUNC_LOCAL lsprof_method_creturn, LCB_ERRBUF ; + 2 pushes = 80, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "_creturn_callback() takes no keyword arguments", .fail
    cmp rsi, 5
    jb .bad_arity
    mov rbx, [rdi]                      ; self
    test qword [rbx + PyProfilerObject.flags], POF_BUILTINS
    jz .ret_none
    mov r12, rdi
    mov rdi, [r12 + ARG3]                 ; callable
    mov rsi, [r12 + ARG4]                 ; arg0
    call lsprof_resolve_cfunc           ; rax = key (or 0)
    test rax, rax
    jz .ret_none
    mov rdi, rbx
    mov rsi, rax
    call lsprof_leave_call
.ret_none:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.bad_arity:
    dec rsi
    lea rdi, [rbp - LCB_ERRBUF]
    mov rcx, rsi
    mov esi, 60
    CSTRING rdx, "_creturn_callback expected 4 arguments, got %ld"
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - LCB_ERRBUF]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_method_creturn

;; ============================================================================
;; Monitoring teardown helper: unregister callbacks, clear events, free tool_id.
;; lsprof_mon_disable(rdi = PyProfilerObject*) -> eax = 0 ok / -1 error
;; ============================================================================
LMD_SELF  equ 8
LMD_ARGS  equ 32                        ; 3 Values at [rbp - 32]
LMD_FSIZE equ 40                        ; + 2 pushes = 56 -> use 48 (+16=64)
DEF_FUNC_LOCAL lsprof_mon_disable, 48
    push rbx
    push r12
    mov [rbp - LMD_SELF], rdi
    mov rbx, rdi

    ; Unregister all 9 monitoring callbacks -> None
    xor r12d, r12d
.lmd_unreg:
    lea rax, [rel lsprof_cb_events]
    mov ecx, [rax + r12*4]
    cmp ecx, -1
    je .lmd_clear_ev
    mov rax, [rbx + PyProfilerObject.tool_id]
    V_PACK_I64 rax, rdx
    mov [rbp - LMD_ARGS], rax
    mov eax, 1
    shl eax, cl
    V_PACK_I64 rax, rdx
    mov [rbp - LMD_ARGS + 8], rax
    LOAD_NONE rax
    mov [rbp - LMD_ARGS + 16], rax
    lea rdi, [rbp - LMD_ARGS]
    mov esi, 3
    call mon_register_callback_fn       ; err: 0 checked below -> .lmd_fail
    ERR_NULL .lmd_fail
    DECREF_V rax, rdx
    inc r12
    jmp .lmd_unreg

.lmd_clear_ev:
    mov rax, [rbx + PyProfilerObject.tool_id]
    V_PACK_I64 rax, rdx
    mov [rbp - LMD_ARGS], rax
    mov rax, V_INT(0)
    mov [rbp - LMD_ARGS + 8], rax
    lea rdi, [rbp - LMD_ARGS]
    mov esi, 2
    call mon_set_events_fn              ; err: 0 checked below -> .lmd_fail
    ERR_NULL .lmd_fail
    DECREF_V rax, rdx

    mov rax, [rbx + PyProfilerObject.tool_id]
    V_PACK_I64 rax, rdx
    mov [rbp - LMD_ARGS], rax
    lea rdi, [rbp - LMD_ARGS]
    mov esi, 1
    call mon_free_tool_id_fn            ; err: 0 checked below -> .lmd_fail
    ERR_NULL .lmd_fail
    DECREF_V rax, rdx

    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.lmd_fail:
    mov eax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_mon_disable

;; ============================================================================
;; Profiler.enable(self, subcalls=True, builtins=True) -> None
;; ============================================================================
LEN_SELF   equ 8
LEN_KW1    equ 16                       ; builtins (KW0 + 8)
LEN_KW0    equ 24                       ; subcalls (base of 2-slot array)
LEN_ALL    equ 32
LEN_CB     equ 40
LEN_ARGS   equ 64                       ; 3 Values at [rbp - 64]
LEN_FSIZE  equ 80                       ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL lsprof_method_enable, LEN_FSIZE
    push rbx
    push r12

    mov rbx, [rdi]                      ; self
    mov [rbp - LEN_SELF], rbx
    mov qword [rbp - LEN_KW0], 0
    mov qword [rbp - LEN_KW1], 0

    ; Parse optional subcalls, builtins (args+1, nargs-1)
    lea rdi, [rdi + ARG1]
    dec rsi
    mov r12, rdi                        ; save user args base
    lea rdx, [rel lsp_enable_kwnames]
    lea rcx, [rbp - LEN_KW0]
    lea r8, [rel lsp_n_enable]
    call math_bind_kw_named
    ERR_M1 .len_fail
    cmp rax, 2
    ja .len_too_many

    ; Positional arg 0 -> subcalls (if provided)
    cmp rax, 1
    jb .len_parse_flags
    cmp qword [rbp - LEN_KW0], 0
    jne .len_dup_sub
    mov rcx, [r12]
    mov [rbp - LEN_KW0], rcx
    cmp rax, 2
    jb .len_parse_flags
    cmp qword [rbp - LEN_KW1], 0
    jne .len_dup_bi
    mov rcx, [r12 + 8]
    mov [rbp - LEN_KW1], rcx

.len_parse_flags:
    mov rdi, [rbp - LEN_KW0]
    test rdi, rdi
    jz .len_chk_bi
    call obj_is_true
    ERR_M1 .len_fail
    and qword [rbx + PyProfilerObject.flags], ~POF_SUBCALLS
    test eax, eax
    jz .len_chk_bi
    or qword [rbx + PyProfilerObject.flags], POF_SUBCALLS
.len_chk_bi:
    mov rdi, [rbp - LEN_KW1]
    test rdi, rdi
    jz .len_use_tool
    call obj_is_true
    ERR_M1 .len_fail
    and qword [rbx + PyProfilerObject.flags], ~POF_BUILTINS
    test eax, eax
    jz .len_use_tool
    or qword [rbx + PyProfilerObject.flags], POF_BUILTINS

.len_use_tool:
    ; sys.monitoring.use_tool_id(self.tool_id, "cProfile")
    mov rax, [rbx + PyProfilerObject.tool_id]
    V_PACK_I64 rax, rdx
    mov [rbp - LEN_ARGS], rax
    CSTRING rdi, "cProfile"
    call str_from_cstr_heap
    test rax, rax
    jz .len_fail
    mov [rbp - LEN_ARGS + 8], rax
    lea rdi, [rbp - LEN_ARGS]
    mov esi, 2
    call mon_use_tool_id_fn             ; err: 0 checked after decref -> .len_tool_in_use
    push rax
    sub rsp, 8
    mov rdi, [rbp - LEN_ARGS + 8]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .len_tool_in_use
    DECREF_V rax, rdx

    ; Register all 9 callbacks on self.tool_id
    mov qword [rbp - LEN_ALL], 0
    xor r12d, r12d
.len_reg_loop:
    lea rax, [rel lsprof_cb_events]
    mov ecx, [rax + r12*4]
    cmp ecx, -1
    je .len_set_events
    lea rax, [rel lsprof_cb_names]
    mov rdi, [rax + r12*8]
    call str_from_cstr_heap
    test rax, rax
    jz .len_fail
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_raw                ; err: 0 checked after decref -> .len_fail
    mov [rbp - LEN_CB], rax
    add rsp, 8
    pop rdi
    call obj_decref
    cmp qword [rbp - LEN_CB], 0
    je .len_fail

    mov rax, [rbx + PyProfilerObject.tool_id]
    V_PACK_I64 rax, rdx
    mov [rbp - LEN_ARGS], rax
    lea rax, [rel lsprof_cb_events]
    mov ecx, [rax + r12*4]
    mov eax, 1
    shl eax, cl
    or [rbp - LEN_ALL], rax
    V_PACK_I64 rax, rdx
    mov [rbp - LEN_ARGS + 8], rax
    mov rax, [rbp - LEN_CB]
    mov [rbp - LEN_ARGS + 16], rax
    lea rdi, [rbp - LEN_ARGS]
    mov esi, 3
    call mon_register_callback_fn       ; err: 0 checked after decref -> .len_fail
    push rax
    sub rsp, 8
    mov rdi, [rbp - LEN_CB]
    DECREF_V rdi, rdx
    add rsp, 8
    pop rax
    test rax, rax
    jz .len_fail
    DECREF_V rax, rdx
    inc r12
    jmp .len_reg_loop

.len_set_events:
    mov rax, [rbx + PyProfilerObject.tool_id]
    V_PACK_I64 rax, rdx
    mov [rbp - LEN_ARGS], rax
    mov rax, [rbp - LEN_ALL]
    V_PACK_I64 rax, rdx
    mov [rbp - LEN_ARGS + 8], rax
    lea rdi, [rbp - LEN_ARGS]
    mov esi, 2
    call mon_set_events_fn              ; err: 0 checked below -> .len_fail
    ERR_NULL .len_fail
    DECREF_V rax, rdx

    or qword [rbx + PyProfilerObject.flags], POF_ENABLED
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.len_tool_in_use:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .len_set_active_err
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.len_set_active_err:
    SET_EXC exc_ValueError_type, "Another profiling tool is already active"
    jmp .len_fail
.len_too_many:
    SET_EXC exc_TypeError_type, "enable() takes at most 2 arguments"
    jmp .len_fail
.len_dup_sub:
    SET_EXC exc_TypeError_type, "enable() got multiple values for argument 'subcalls'"
    jmp .len_fail
.len_dup_bi:
    SET_EXC exc_TypeError_type, "enable() got multiple values for argument 'builtins'"
.len_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_method_enable

;; ============================================================================
;; Profiler.disable(self) -> None
;; ============================================================================
DEF_FUNC_LOCAL lsprof_method_disable, 8      ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "disable() takes no keyword arguments", .fail
    mov rbx, [rdi]
    test qword [rbx + PyProfilerObject.flags], POF_EXT_TIMER
    jnz .ext_err
    test qword [rbx + PyProfilerObject.flags], POF_ENABLED
    jz .check_pending
    mov rdi, rbx
    call lsprof_mon_disable
    ERR_M1 .fail
    and qword [rbx + PyProfilerObject.flags], ~POF_ENABLED
    mov rdi, rbx
    call lsprof_flush_unmatched
.check_pending:
    mov rdi, rbx
    call lsprof_pending_exc
    ERR_M1 .fail
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.ext_err:
    SET_EXC exc_RuntimeError_type, "cannot disable profiler in external timer"
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC lsprof_method_disable

;; ============================================================================
;; Profiler.clear(self) -> None
;; ============================================================================
DEF_FUNC_LOCAL lsprof_method_clear, 8        ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "clear() takes no keyword arguments", .fail
    mov rbx, [rdi]
    test qword [rbx + PyProfilerObject.flags], POF_EXT_TIMER
    jnz .ext_err
    mov rdi, rbx
    call lsprof_clear_entries
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.ext_err:
    SET_EXC exc_RuntimeError_type, "cannot clear profiler in external timer"
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC lsprof_method_clear

;; ============================================================================
;; lsprof_stats_subentry_cb(rdi = ProfilerSubEntry*, rsi = StatsCollector*)
;;   -> eax = 0 ok / -1 error
;; ============================================================================
DEF_FUNC_LOCAL lsprof_stats_subentry_cb, 8 ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi                        ; subentry
    mov r12, rsi                        ; collector

    lea rdi, [rel profiler_subentry_type]
    call structseq_new
    test rax, rax
    jz .lss_fail
    mov r13, rax                        ; sinfo
    mov r8, [r13 + PyTupleObject.ob_item]

    ; [0] code = callee->userObj (INCREF)
    mov rcx, [rbx + ProfilerSubEntry.key]
    mov rax, [rcx + ProfilerEntry.userObj]
    INCREF_V rax, rdx
    mov [r8], rax

    ; [1] callcount
    mov rax, [rbx + ProfilerSubEntry.callcount]
    V_PACK_I64 rax, rdx
    mov [r8 + 8], rax

    ; [2] reccallcount
    mov rax, [rbx + ProfilerSubEntry.reccallcount]
    V_PACK_I64 rax, rdx
    mov [r8 + 16], rax

    ; [3] totaltime = factor * tt
    cvtsi2sd xmm0, qword [rbx + ProfilerSubEntry.tt]
    mulsd xmm0, [r12 + StatsCollector.factor]
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    mov [r8 + 24], rax

    ; [4] inlinetime = factor * it
    cvtsi2sd xmm0, qword [rbx + ProfilerSubEntry.it]
    mulsd xmm0, [r12 + StatsCollector.factor]
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    mov [r8 + 32], rax

    mov rdi, [r12 + StatsCollector.sublist]
    mov rsi, r13
    call list_append                    ; err: -1 checked after decref -> .lss_fail
    push rax
    sub rsp, 8
    mov rdi, r13
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    js .lss_fail
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lss_fail:
    mov eax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_stats_subentry_cb

;; ============================================================================
;; lsprof_stats_entry_cb(rdi = ProfilerEntry*, rsi = StatsCollector*)
;;   -> eax = 0 ok / -1 error
;; ============================================================================
DEF_FUNC_LOCAL lsprof_stats_entry_cb, 8 ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi                        ; entry
    mov r12, rsi                        ; collector

    cmp qword [rbx + ProfilerEntry.callcount], 0
    je .lse_ok

    cmp qword [rbx + ProfilerEntry.calls], 0
    je .lse_no_calls
    xor edi, edi
    call list_new
    test rax, rax
    jz .lse_fail
    mov [r12 + StatsCollector.sublist], rax
    mov rdi, [rbx + ProfilerEntry.calls]
    lea rsi, [rel lsprof_stats_subentry_cb]
    mov rdx, r12
    call rtree_enum
    test eax, eax
    jnz .lse_drop_sub
    jmp .lse_make_entry

.lse_no_calls:
    LOAD_NONE rax
    INCREF rax
    mov [r12 + StatsCollector.sublist], rax

.lse_make_entry:
    lea rdi, [rel profiler_entry_type]
    call structseq_new
    test rax, rax
    jz .lse_drop_sub
    mov r13, rax
    mov r8, [r13 + PyTupleObject.ob_item]

    ; [0] code
    mov rax, [rbx + ProfilerEntry.userObj]
    INCREF_V rax, rdx
    mov [r8], rax

    ; [1] callcount
    mov rax, [rbx + ProfilerEntry.callcount]
    V_PACK_I64 rax, rdx
    mov [r8 + 8], rax

    ; [2] reccallcount
    mov rax, [rbx + ProfilerEntry.reccallcount]
    V_PACK_I64 rax, rdx
    mov [r8 + 16], rax

    ; [3] totaltime
    cvtsi2sd xmm0, qword [rbx + ProfilerEntry.tt]
    mulsd xmm0, [r12 + StatsCollector.factor]
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    mov [r8 + 24], rax

    ; [4] inlinetime
    cvtsi2sd xmm0, qword [rbx + ProfilerEntry.it]
    mulsd xmm0, [r12 + StatsCollector.factor]
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    mov [r8 + 32], rax

    ; [5] calls (transfer owned ref from collector.sublist)
    mov rax, [r12 + StatsCollector.sublist]
    mov [r8 + 40], rax
    mov qword [r12 + StatsCollector.sublist], 0

    mov rdi, [r12 + StatsCollector.list]
    mov rsi, r13
    call list_append                    ; err: -1 checked after decref -> .lse_fail
    push rax
    sub rsp, 8
    mov rdi, r13
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    js .lse_fail

.lse_ok:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lse_drop_sub:
    mov rdi, [r12 + StatsCollector.sublist]
    mov qword [r12 + StatsCollector.sublist], 0
    XDECREF_V rdi, rcx
.lse_fail:
    mov eax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_stats_entry_cb

;; ============================================================================
;; Profiler.getstats(self) -> list of profiler_entry
;; ============================================================================
LGS_COL   equ 32                        ; StatsCollector (24 bytes) at [rbp - 32]
LGS_FSIZE equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL lsprof_method_getstats, LGS_FSIZE
    push rbx
    NO_KEYWORDS_RET "getstats() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call lsprof_pending_exc
    ERR_M1 .fail

    ; factor = external_unit if (external_timer && external_unit != 0.0) else 1e-9
    movsd xmm0, [rel lsp_1e_9]
    cmp qword [rbx + PyProfilerObject.external_timer], 0
    je .lgs_have_factor
    movsd xmm1, [rbx + PyProfilerObject.external_unit]
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    je .lgs_have_factor
    movsd xmm0, xmm1
.lgs_have_factor:
    movsd [rbp - LGS_COL + StatsCollector.factor], xmm0
    mov qword [rbp - LGS_COL + StatsCollector.sublist], 0

    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - LGS_COL + StatsCollector.list], rax

    mov rdi, [rbx + PyProfilerObject.entries]
    lea rsi, [rel lsprof_stats_entry_cb]
    lea rdx, [rbp - LGS_COL]
    call rtree_enum
    test eax, eax
    jnz .lgs_drop_list
    mov rax, [rbp - LGS_COL + StatsCollector.list]
    pop rbx
    leave
    ret
.lgs_drop_list:
    mov rdi, [rbp - LGS_COL + StatsCollector.list]
    call obj_decref
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC lsprof_method_getstats

;; ============================================================================
;; lsprof_init_impl(rdi = PyProfilerObject*, rsi = user_args, rdx = user_nargs)
;;   -> eax = 0 on success, -1 with exception pending
;; ============================================================================
LIN_SELF  equ 8
LIN_KW3   equ 16                        ; builtins (KW0 + 24)
LIN_KW2   equ 24                        ; subcalls (KW0 + 16)
LIN_KW1   equ 32                        ; timeunit (KW0 + 8)
LIN_KW0   equ 40                        ; timer    (base of 4-slot array)
LIN_FSIZE equ 48                        ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL lsprof_init_impl, LIN_FSIZE
    push rbx
    push r12
    mov rbx, rdi                        ; self
    mov [rbp - LIN_SELF], rbx
    mov qword [rbp - LIN_KW0], 0
    mov qword [rbp - LIN_KW1], 0
    mov qword [rbp - LIN_KW2], 0
    mov qword [rbp - LIN_KW3], 0

    mov r12, rsi                        ; user args base
    mov rdi, rsi
    mov rsi, rdx                        ; user nargs
    lea rdx, [rel lsp_init_kwnames]
    lea rcx, [rbp - LIN_KW0]
    lea r8, [rel lsp_n_Profiler]
    call math_bind_kw_named
    ERR_M1 .lin_fail
    cmp rax, 4
    ja .lin_too_many

    ; Fill positional args 0..3 into ascending slots KW0..KW3
    xor ecx, ecx
.lin_pos:
    cmp rcx, rax
    jae .lin_apply
    cmp qword [rbp - LIN_KW0 + rcx*8], 0
    jne .lin_dup
    mov r9, [r12 + rcx*8]
    mov [rbp - LIN_KW0 + rcx*8], r9
    inc rcx
    jmp .lin_pos
.lin_dup:
    SET_EXC exc_TypeError_type, "Profiler() got multiple values for argument"
    jmp .lin_fail

.lin_apply:
    ; Validate timeunit first (before mutating self)
    xorpd xmm0, xmm0
    mov rdi, [rbp - LIN_KW1]
    test rdi, rdi
    jz .lin_unit_ok
    call math_to_double                 ; err: >0 ok, 0 sets TypeError, -1 pending -> .lin_fail
    test eax, eax
    jg .lin_unit_ok
    jl .lin_fail
    SET_EXC exc_TypeError_type, "must be real number"
    jmp .lin_fail
.lin_unit_ok:
    movsd [rbx + PyProfilerObject.external_unit], xmm0

    ; Validate subcalls (default True)
    mov r12d, 1
    mov rdi, [rbp - LIN_KW2]
    test rdi, rdi
    jz .lin_sub_ok
    call obj_is_true
    ERR_M1 .lin_fail
    mov r12d, eax
.lin_sub_ok:
    and qword [rbx + PyProfilerObject.flags], ~POF_SUBCALLS
    test r12d, r12d
    jz .lin_chk_bi
    or qword [rbx + PyProfilerObject.flags], POF_SUBCALLS

.lin_chk_bi:
    ; Validate builtins (default True)
    mov r12d, 1
    mov rdi, [rbp - LIN_KW3]
    test rdi, rdi
    jz .lin_bi_ok
    call obj_is_true
    ERR_M1 .lin_fail
    mov r12d, eax
.lin_bi_ok:
    and qword [rbx + PyProfilerObject.flags], ~POF_BUILTINS
    test r12d, r12d
    jz .lin_timer
    or qword [rbx + PyProfilerObject.flags], POF_BUILTINS

.lin_timer:
    mov rax, [rbp - LIN_KW0]
    test rax, rax
    jz .lin_timer_swap
    INCREF_V rax, rdx
.lin_timer_swap:
    mov rdi, [rbx + PyProfilerObject.external_timer]
    mov [rbx + PyProfilerObject.external_timer], rax
    XDECREF_V rdi, rdx

    mov qword [rbx + PyProfilerObject.tool_id], LSPROF_TOOL_ID
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.lin_too_many:
    SET_EXC exc_TypeError_type, "Profiler() takes at most 4 arguments"
.lin_fail:
    mov eax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_init_impl

;; ============================================================================
;; Profiler.__init__(self, timer=None, timeunit=0.0, subcalls=True, builtins=True)
;;   -> None
;; ============================================================================
DEF_FUNC_LOCAL lsprof_method_init
    mov rax, [rdi]                      ; self
    lea rcx, [rdi + ARG1]                  ; user_args
    dec rsi                             ; user_nargs
    mov rdi, rax
    mov rdx, rsi
    mov rsi, rcx
    call lsprof_init_impl
    ERR_M1 .fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC lsprof_method_init

;; ============================================================================
;; lsprof_tp_new(rdi = cls, rsi = args, rdx = nargs) -> PyProfilerObject* or 0
;; ============================================================================
LPN_CLS   equ 8
LPN_ARGS  equ 16
LPN_NARGS equ 24
LPN_SIZE  equ 32
LPN_OBJ   equ 40
LPN_FSIZE equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL lsprof_tp_new, LPN_FSIZE
    mov [rbp - LPN_CLS], rdi
    mov [rbp - LPN_ARGS], rsi
    mov [rbp - LPN_NARGS], rdx
    mov rax, [rdi + PyTypeObject.tp_basicsize]
    cmp rax, PyProfilerObject_size
    jae .sz_ok
    mov rax, PyProfilerObject_size
.sz_ok:
    mov [rbp - LPN_SIZE], rax
    mov rdi, rax
    call gc_alloc
    test rax, rax
    jz .fail
    mov [rbp - LPN_OBJ], rax

    ; Zero object body + subclass tail slots
    mov ecx, 24
    mov rdx, [rbp - LPN_SIZE]
.zero_loop:
    cmp rcx, rdx
    jae .zero_done
    mov qword [rax + rcx], 0
    add rcx, 8
    jmp .zero_loop
.zero_done:
    mov rdi, [rbp - LPN_CLS]
    mov [rax + PyObject.ob_type], rdi
    test dword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .no_type_ref
    INCREF rdi
.no_type_ref:
    mov qword [rax + PyProfilerObject.flags], POF_SUBCALLS | POF_BUILTINS
    mov qword [rax + PyProfilerObject.tool_id], LSPROF_TOOL_ID
    mov rdi, rax
    call gc_track

    ; Direct _lsprof.Profiler(...) construction bypasses MRO __init__ in
    ; type_call, so run lsprof_init_impl here; subclasses run __init__ via MRO.
    mov rax, [rbp - LPN_CLS]
    lea rcx, [rel profiler_type]
    cmp rax, rcx
    jne .ret_obj
    mov rdi, [rbp - LPN_OBJ]
    mov rsi, [rbp - LPN_ARGS]
    mov rdx, [rbp - LPN_NARGS]
    call lsprof_init_impl
    test eax, eax
    js .init_fail
.ret_obj:
    mov rax, [rbp - LPN_OBJ]
    leave
    ret
.init_fail:
    mov rdi, [rbp - LPN_OBJ]
    call obj_decref
.fail:
    xor eax, eax
    leave
    ret
END_FUNC lsprof_tp_new

;; ============================================================================
;; lsprof_clear_fields(rdi = PyProfilerObject*) -> void
;; ============================================================================
LCF_EXC   equ 8
LCF_FSIZE equ 24                        ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL lsprof_clear_fields, LCF_FSIZE
    push rbx
    push r12
    push r13
    mov rbx, rdi

    ; Preserve any active exception during dealloc/GC teardown so
    ; lsprof_mon_disable / external_timer never run with an exception pending.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - LCF_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0

    test qword [rbx + PyProfilerObject.flags], POF_ENABLED
    jz .lcf_flush
    and qword [rbx + PyProfilerObject.flags], ~POF_ENABLED
    mov rdi, rbx
    call lsprof_mon_disable
    test eax, eax
    jns .lcf_flush
    mov rdi, rbx
    call lsprof_report_timer_err
.lcf_flush:
    mov rdi, rbx
    call lsprof_flush_unmatched
    mov rdi, rbx
    call lsprof_clear_entries

    mov rax, [rbp - LCF_EXC]
    mov [gs:ThreadState.current_exception], rax

    mov rdi, [rbx + PyProfilerObject.external_timer]
    mov qword [rbx + PyProfilerObject.external_timer], 0
    XDECREF_V rdi, rcx

    ; Clear subclass __dict__/__slots__ past PyProfilerObject_size
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PyProfilerObject_size
.lcf_tail:
    cmp r13, r12
    jae .lcf_done
    mov rax, [rbx + r13]
    mov qword [rbx + r13], 0
    XDECREF_V rax, rdx
    add r13, 8
    jmp .lcf_tail
.lcf_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_clear_fields

;; ============================================================================
;; lsprof_tp_clear(rdi = PyProfilerObject*) -> eax = 0
;; ============================================================================
DEF_FUNC_LOCAL lsprof_tp_clear
    call lsprof_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC lsprof_tp_clear

;; ============================================================================
;; lsprof_tp_dealloc(rdi = PyProfilerObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL lsprof_tp_dealloc, 0     ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call lsprof_clear_fields
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    mov rdi, r12
    call obj_decref
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_tp_dealloc

;; ============================================================================
;; lsprof_tp_traverse(rdi = PyProfilerObject*) -> void (visitor in r14)
;; ============================================================================
DEF_FUNC_LOCAL lsprof_tp_traverse, 8    ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov rdi, [rbx + PyProfilerObject.external_timer]
    VISIT_V rdi, rax

    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR rax
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PyProfilerObject_size
.tail_loop:
    cmp r13, r12
    jae .done
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    add r13, 8
    jmp .tail_loop
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_tp_traverse

;; ============================================================================
;; lsprof_module_create() -> PyModuleObject* (_lsprof)
;; ============================================================================
LMC_KEY   equ 8
LMC_FSIZE equ 16                        ; + 2 pushes = 32, 16-aligned
global lsprof_module_create
DEF_FUNC lsprof_module_create, LMC_FSIZE
    push rbx
    push r12

    ; 1. Initialize structseq types
    lea rdi, [rel profiler_entry_type]
    call structseq_init_type
    lea rdi, [rel profiler_subentry_type]
    call structseq_init_type

    ; 2. Populate profiler_type.tp_dict
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel lsp_n_init]
    lea rdx, [rel lsprof_method_init]
    mov ecx, 1
    mov r8, -7                          ; max_args=5 (self + 4), keywords ok
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lsp_n_enable]
    lea rdx, [rel lsprof_method_enable]
    mov ecx, 1
    mov r8, -5                          ; max_args=3 (self + 2), keywords ok
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lsp_n_disable]
    lea rdx, [rel lsprof_method_disable]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lsp_n_clear]
    lea rdx, [rel lsprof_method_clear]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lsp_n_getstats]
    lea rdx, [rel lsprof_method_getstats]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lsp_n_pystart]
    lea rdx, [rel lsprof_method_pystart]
    xor ecx, ecx
    mov r8, -1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lsp_n_pyreturn]
    lea rdx, [rel lsprof_method_pyreturn]
    xor ecx, ecx
    mov r8, -1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lsp_n_ccall]
    lea rdx, [rel lsprof_method_ccall]
    xor ecx, ecx
    mov r8, -1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lsp_n_creturn]
    lea rdx, [rel lsprof_method_creturn]
    xor ecx, ecx
    mov r8, -1
    call add_method_to_dict_checked

    lea rax, [rel profiler_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 3. Build _lsprof module dict
    call dict_new
    mov r12, rax

    lea rdi, [rel lsp_n_Profiler]
    call str_from_cstr_heap
    mov [rbp - LMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel profiler_type]
    call dict_set_str
    mov rdi, [rbp - LMC_KEY]
    call obj_decref

    lea rdi, [rel lsp_n_profiler_entry]
    call str_from_cstr_heap
    mov [rbp - LMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel profiler_entry_type]
    call dict_set_str
    mov rdi, [rbp - LMC_KEY]
    call obj_decref

    lea rdi, [rel lsp_n_profiler_subentry]
    call str_from_cstr_heap
    mov [rbp - LMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel profiler_subentry_type]
    call dict_set_str
    mov rdi, [rbp - LMC_KEY]
    call obj_decref

    lea rdi, [rel lsp_n_module]
    call str_from_cstr_heap
    mov [rbp - LMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - LMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref

    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC lsprof_module_create

section .data
align 8
global profiler_type
profiler_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq lsp_tp_name                      ; tp_name
    dq PyProfilerObject_size            ; tp_basicsize
    dq lsprof_tp_dealloc                ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init (in tp_dict)
    dq lsprof_tp_new                    ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in lsprof_module_create)
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                                ; tp_bases
    dq lsprof_tp_traverse               ; tp_traverse
    dq lsprof_tp_clear                  ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global profiler_entry_type
profiler_entry_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL
    dq 0                                ; ob_tid=0, ob_mutex=0
    dq type_type                        ; ob_type
    dq lsp_entry_tp_name                ; tp_name
    dq PyTupleObject_size               ; tp_basicsize
    dq structseq_dealloc                ; tp_dealloc
    dq structseq_repr                   ; tp_repr
    dq structseq_repr                   ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq structseq_getattr                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS         ; tp_flags
    dq 0                                ; tp_bases
    dq 0                                ; tp_traverse
    dq 0                                ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq lsp_entry_desc                   ; STRUCTSEQ_DESC

align 8
global profiler_subentry_type
profiler_subentry_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL
    dq 0                                ; ob_tid=0, ob_mutex=0
    dq type_type                        ; ob_type
    dq lsp_subentry_tp_name             ; tp_name
    dq PyTupleObject_size               ; tp_basicsize
    dq structseq_dealloc                ; tp_dealloc
    dq structseq_repr                   ; tp_repr
    dq structseq_repr                   ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq structseq_getattr                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS         ; tp_flags
    dq 0                                ; tp_bases
    dq 0                                ; tp_traverse
    dq 0                                ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq lsp_subentry_desc                ; STRUCTSEQ_DESC

section .rodata
align 8
lsp_1e9:            dq 1.0e9
lsp_1e_9:           dq 1.0e-9

lsp_n_module:           db "_lsprof", 0
lsp_tp_name:            db "_lsprof.Profiler", 0
lsp_n_Profiler:         db "Profiler", 0
lsp_entry_tp_name:      db "_lsprof.profiler_entry", 0
lsp_n_profiler_entry:   db "profiler_entry", 0
lsp_subentry_tp_name:   db "_lsprof.profiler_subentry", 0
lsp_n_profiler_subentry:db "profiler_subentry", 0

lsp_n_init:         db "__init__", 0
lsp_n_enable:       db "enable", 0
lsp_n_disable:      db "disable", 0
lsp_n_clear:        db "clear", 0
lsp_n_getstats:     db "getstats", 0
lsp_n_pystart:      db "_pystart_callback", 0
lsp_n_pyreturn:     db "_pyreturn_callback", 0
lsp_n_ccall:        db "_ccall_callback", 0
lsp_n_creturn:      db "_creturn_callback", 0

lsp_kw_timer:       db "timer", 0
lsp_kw_timeunit:    db "timeunit", 0
lsp_kw_subcalls:    db "subcalls", 0
lsp_kw_builtins:    db "builtins", 0

lsp_f_code:         db "code", 0
lsp_f_callcount:    db "callcount", 0
lsp_f_reccallcount: db "reccallcount", 0
lsp_f_totaltime:    db "totaltime", 0
lsp_f_inlinetime:   db "inlinetime", 0
lsp_f_calls:        db "calls", 0

align 8
lsp_init_kwnames:
    dq lsp_kw_timer, lsp_kw_timeunit, lsp_kw_subcalls, lsp_kw_builtins, 0

lsp_enable_kwnames:
    dq lsp_kw_subcalls, lsp_kw_builtins, 0

align 8
lsp_entry_fields:
    dq lsp_f_code, 0
    dq lsp_f_callcount, 1
    dq lsp_f_reccallcount, 2
    dq lsp_f_totaltime, 3
    dq lsp_f_inlinetime, 4
    dq lsp_f_calls, 5

align 8
lsp_entry_desc:
    dq 6                                ; n_in_sequence
    dq 6                                ; n_fields
    dq lsp_entry_fields

align 8
lsp_subentry_fields:
    dq lsp_f_code, 0
    dq lsp_f_callcount, 1
    dq lsp_f_reccallcount, 2
    dq lsp_f_totaltime, 3
    dq lsp_f_inlinetime, 4

align 8
lsp_subentry_desc:
    dq 5                                ; n_in_sequence
    dq 5                                ; n_fields
    dq lsp_subentry_fields

; Monitoring callback table (matching CPython Modules/_lsprof.c:callback_table)
align 4
lsprof_cb_events:
    dd MON_EV_PY_START
    dd MON_EV_PY_RESUME
    dd MON_EV_PY_THROW
    dd MON_EV_PY_RETURN
    dd MON_EV_PY_YIELD
    dd MON_EV_PY_UNWIND
    dd MON_EV_CALL
    dd MON_EV_C_RETURN
    dd MON_EV_C_RAISE
    dd -1

align 8
lsprof_cb_names:
    dq lsp_n_pystart
    dq lsp_n_pystart
    dq lsp_n_pystart
    dq lsp_n_pyreturn
    dq lsp_n_pyreturn
    dq lsp_n_pyreturn
    dq lsp_n_ccall
    dq lsp_n_creturn
    dq lsp_n_creturn
