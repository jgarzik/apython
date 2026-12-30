; gc.asm - the `gc` module, and what the collector reports at shutdown.
;
; The module is the Python-visible side of src/gc.asm: collect, the switches,
; counts, thresholds and debug flags, gc.garbage and gc.callbacks, and the
; walks over tracked objects.

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"

extern dict_set_str
extern dict_new
extern obj_decref
extern str_from_cstr_heap
extern builtin_func_new
extern list_new
extern tuple_new
extern obj_as_index
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type

extern gc_collect_gen
extern gc_walk_generation
extern gc_stat_counters
extern gc_enabled
extern gc_debug
extern gc_garbage_list
extern gc_callbacks_list
extern list_type
extern tuple_type
extern dict_type
extern set_type
extern frozenset_type
extern list_append
extern gc_get_gen0_count
extern gc_gen1_collections
extern gc_gen2_collections
extern gc_gen0_threshold
extern gc_gen1_threshold
extern gc_gen2_threshold

section .text

;; ============================================================================
;; gc_mod_collect(args, nargs) -> the number of unreachable objects found
;;   collect(generation=2)
;; ============================================================================
GMC_GEN   equ 8
GMCF_FRAME equ 24           ; + 1 push (rbx) = 32, 16-aligned

DEF_FUNC gc_mod_collect, GMCF_FRAME
    push rbx
    mov qword [rbp - GMC_GEN], 2    ; default: full collection
    mov rbx, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rbx, rbx
    jz .gmc_pos_only
    mov rcx, [rbx + PyTupleObject.ob_size]
    sub rsi, rcx                    ; rsi = npos
    cmp rcx, 1
    ja .gmc_badkw
    test rsi, rsi
    jnz .gmc_args                   ; positional + keyword -> duplicate/too many
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rax, [rax]
    push rdi
    sub rsp, 8
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "generation"
    call str_data_cmp
    add rsp, 8
    pop rdi
    test eax, eax
    jnz .gmc_badkw
    mov rdi, [rdi]                  ; kw value
    jmp .gmc_parse_gen
.gmc_pos_only:
    cmp rsi, 1
    ja .gmc_args
    test rsi, rsi
    jz .gmc_have_gen
    mov rdi, [rdi]
.gmc_parse_gen:
    call obj_as_index
    ERR_M1 .idx_fail
    test rax, rax
    jl .gmc_range
    cmp rax, 2
    jg .gmc_range
    mov [rbp - GMC_GEN], rax
.gmc_have_gen:
    mov edi, [rbp - GMC_GEN]
    call gc_collect_gen
    mov rdi, rax
    call val_from_i64
    pop rbx
    leave
    ret

.gmc_badkw:
    SET_EXC exc_TypeError_type, "collect() got an unexpected keyword argument"
    jmp .idx_fail
.gmc_args:
    SET_EXC exc_TypeError_type, "collect() takes at most 1 argument"
    jmp .idx_fail
.gmc_range:
    SET_EXC exc_ValueError_type, "invalid generation"
.idx_fail:                      ; not an index: the exception is pending
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gc_mod_collect

;; ============================================================================
;; gc_mod_enable(rdi = args, rsi = nargs) -> rax = None Value
;; enable / disable / isenabled
;; ============================================================================
DEF_FUNC gc_mod_enable
    test rsi, rsi
    jnz .gm_takes_no_enable
    mov qword [rel gc_enabled], 1
    LOAD_NONE rax
    leave
    ret
.gm_takes_no_enable:
    CSTRING rdi, "gc.enable() takes no arguments ("
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
    RET_NULL
    leave
    ret
END_FUNC gc_mod_enable

;; gc_mod_disable(rdi = args, rsi = nargs) -> rax = None Value
DEF_FUNC gc_mod_disable
    test rsi, rsi
    jnz .gm_takes_no_disable
    mov qword [rel gc_enabled], 0
    LOAD_NONE rax
    leave
    ret
.gm_takes_no_disable:
    CSTRING rdi, "gc.disable() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    leave
    ret
END_FUNC gc_mod_disable

;; gc_mod_isenabled(rdi = args, rsi = nargs) -> rax = bool Value
DEF_FUNC gc_mod_isenabled
    test rsi, rsi
    jnz .gm_takes_no_isenabled
    cmp qword [rel gc_enabled], 0
    je .gmi_false
    RET_TRUE
    leave
    ret
.gmi_false:
    RET_FALSE
    leave
    ret
.gm_takes_no_isenabled:
    CSTRING rdi, "gc.isenabled() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    leave
    ret
END_FUNC gc_mod_isenabled

;; ============================================================================
;; get_count() / get_threshold() -> a 3-tuple each
;;
;; gm_three(rdi = the first, rsi = the second, rdx = the third) -> a tuple
;; ============================================================================
GM3_A     equ 8
GM3_B     equ 16
GM3_C     equ 24
GM3_TUP   equ 32
GM3_FRAME equ 48            ; + 0 pushes = 48

DEF_FUNC_LOCAL gm_three, GM3_FRAME
    mov [rbp - GM3_A], rdi
    mov [rbp - GM3_B], rsi
    mov [rbp - GM3_C], rdx
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .gm3_out
    mov [rbp - GM3_TUP], rax

    mov rdi, [rbp - GM3_A]
    call val_from_i64
    mov rcx, [rbp - GM3_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax

    mov rdi, [rbp - GM3_B]
    call val_from_i64
    mov rcx, [rbp - GM3_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax

    mov rdi, [rbp - GM3_C]
    call val_from_i64
    mov rcx, [rbp - GM3_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 16], rax

    mov rax, [rbp - GM3_TUP]
.gm3_out:
    leave
    ret
END_FUNC gm_three

; CPython's get_count() is (allocations since the last gen0 pass, gen0
; collections since the last gen1 pass, gen1 collections since the last gen2
; pass) -- only the first is an object count.  The last two were reported
; from a pair of counters nothing ever incremented, so they were always 0;
; the collector's real ones are gc_gen1_collections and gc_gen2_collections,
; which are also what its own thresholds are compared against.
;; gc_mod_get_count(rdi = args, rsi = nargs) -> rax = 3-tuple Value
DEF_FUNC gc_mod_get_count
    test rsi, rsi
    jnz .gmgc_args
    call gc_get_gen0_count
    mov rdi, rax
    mov rsi, [rel gc_gen1_collections]
    mov rdx, [rel gc_gen2_collections]
    call gm_three
    leave
    ret
.gmgc_args:
    SET_EXC exc_TypeError_type, "get_count() takes no arguments"
    leave
    ret
END_FUNC gc_mod_get_count

;; gc_mod_get_threshold(rdi = args, rsi = nargs) -> rax = 3-tuple Value
DEF_FUNC gc_mod_get_threshold
    test rsi, rsi
    jnz .gmgt_args
    mov rdi, [rel gc_gen0_threshold]
    mov rsi, [rel gc_gen1_threshold]
    mov rdx, [rel gc_gen2_threshold]
    call gm_three
    leave
    ret
.gmgt_args:
    SET_EXC exc_TypeError_type, "get_threshold() takes no arguments"
    leave
    ret
END_FUNC gc_mod_get_threshold

;; ============================================================================
;; gc_mod_set_threshold(rdi = args, rsi = nargs) -> rax = None Value
;; set_threshold(gen0[, gen1[, gen2]])
;; ============================================================================
GST_ARGS  equ 8
GST_NARGS equ 16
GST_FRAME equ 32            ; + 0 pushes = 32

DEF_FUNC gc_mod_set_threshold, GST_FRAME
    test rsi, rsi
    jz .gst_args
    cmp rsi, 3
    ja .gst_args
    mov [rbp - GST_ARGS], rdi
    mov [rbp - GST_NARGS], rsi

    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .idx_fail
    mov [rel gc_gen0_threshold], rax

    cmp qword [rbp - GST_NARGS], 2
    jl .gst_done
    mov rdi, [rbp - GST_ARGS]
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .idx_fail
    mov [rel gc_gen1_threshold], rax

    cmp qword [rbp - GST_NARGS], 3
    jl .gst_done
    mov rdi, [rbp - GST_ARGS]
    mov rdi, [rdi + ARG2]
    call obj_as_index
    ERR_M1 .idx_fail
    mov [rel gc_gen2_threshold], rax

.gst_done:
    LOAD_NONE rax
    leave
    ret
.gst_args:
    SET_EXC exc_TypeError_type, "set_threshold() takes 1 to 3 arguments"
    leave
    ret
.idx_fail:                      ; not an index: the exception is pending
    xor eax, eax
    leave
    ret
END_FUNC gc_mod_set_threshold

;; ============================================================================
;; get_objects([generation]) -> a list of every tracked object
;;
;; The three generations are circular doubly-linked lists with static
;; sentinels, so this is a walk; gc_walk_generation does it with the
;; collector's own reentrancy flag raised.  With no argument, or with None,
;; every generation, oldest first -- which is the order CPython's own
;; get_objects builds its list in.
;; ============================================================================
GGO_LIST  equ 8
GGO_GEN   equ 16
GGO_ARG   equ 24
GGO_FRAME equ 40            ; + 1 push = 48, 16-aligned

DEF_FUNC gc_mod_get_objects, GGO_FRAME
    push rbx
    ; Accept optional positional or keyword `generation=None`.
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .ggo_pos
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp qword [rax + PyTupleObject.ob_size], 1
    jne .ggo_args
    cmp rsi, 1
    jne .ggo_args
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rcx, [rcx]
    push rdi
    push rsi
    lea rdi, [rcx + PyStrObject.data]
    CSTRING rsi, "generation"
    extern str_data_cmp
    call str_data_cmp
    pop rsi
    pop rdi
    test eax, eax
    jnz .ggo_args
.ggo_pos:
    cmp rsi, 1
    ja .ggo_args
    mov qword [rbp - GGO_GEN], -1       ; all of them
    LOAD_NONE rax
    mov [rbp - GGO_ARG], rax
    test rsi, rsi
    jz .ggo_have_gen
    mov rdi, [rdi]
    mov [rbp - GGO_ARG], rdi
    LOAD_NONE rax
    cmp rdi, rax
    je .ggo_have_gen
    call obj_as_index
    ERR_M1 .ggo_fail
    cmp rax, -1
    jl .ggo_neg
    cmp rax, 2
    jg .ggo_range
    mov [rbp - GGO_GEN], rax    ; -1 means all of them, as CPython has it
.ggo_have_gen:
    ; CPython 3.12 passes generation int (-1 when omitted or None) to gc.get_objects audit.
    mov rdi, [rbp - GGO_GEN]
    call val_from_i64
    mov [rbp - GGO_ARG], rax
    extern audit_emit_cstr1
    CSTRING rdi, "gc.get_objects"
    mov rsi, rax
    call audit_emit_cstr1       ; err: preserved across arg decref below
    push rax
    sub rsp, 8
    mov rdi, [rbp - GGO_ARG]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_M1 .ggo_fail
    xor edi, edi
    call list_new
    mov [rbp - GGO_LIST], rax

    mov rbx, [rbp - GGO_GEN]
    test rbx, rbx
    jge .ggo_one
    xor ebx, ebx
.ggo_all_loop:
    cmp rbx, 3
    jge .ggo_out
    mov rdi, rbx
    mov rsi, [rbp - GGO_LIST]
    call gc_walk_generation
    inc rbx
    jmp .ggo_all_loop

.ggo_one:
    mov rdi, rbx
    mov rsi, [rbp - GGO_LIST]
    call gc_walk_generation

.ggo_out:
    mov rax, [rbp - GGO_LIST]
    pop rbx
    leave
    ret

.ggo_args:
    FAIL exc_TypeError_type, "get_objects() takes at most 1 argument", .ggo_fail
.ggo_neg:
    FAIL exc_ValueError_type, "generation parameter cannot be negative", .ggo_fail
.ggo_range:
    FAIL exc_ValueError_type, "generation parameter must be less than the number of available generations (3)", .ggo_fail
.ggo_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gc_mod_get_objects

;; ============================================================================
;; get_referrers(*objs) -> everything that refers to any of the arguments
;;
;; No edge is recorded in the other direction, and CPython records none
;; either: it walks every tracked object and asks whether that one points at
;; the argument, which is O(heap) per call and is what this does.  The
;; traverse is the only thing that knows an object's edges, so the walk hangs
;; a filter off the same gm_referents_out hook get_referents uses.
;; ============================================================================
GGF_ARGS  equ 8
GGF_NARGS equ 16
GGF_LIST  equ 24
GGF_ALL   equ 32            ; every tracked object, from gc_walk_generation
GGF_I     equ 40
GGF_FRAME equ 48            ; 40 used + 8 pad = 48, 16-aligned
DEF_FUNC gc_mod_get_referrers, GGF_FRAME
    push rbx
    push r12
    push r13
    push r14                    ; four pushes keep rsp 16-aligned at the calls
    mov [rbp - GGF_ARGS], rdi
    mov [rbp - GGF_NARGS], rsi

        INTERP_GET rax, audit_count
    test rax, rax
    je .ggf_no_audit
    mov rdi, rsi
    call tuple_new
    mov rbx, rax
    mov r12, [rbx + PyTupleObject.ob_item]
    mov r13, [rbp - GGF_ARGS]
    xor ecx, ecx
.ggf_aud_fill:
    cmp rcx, [rbp - GGF_NARGS]
    jge .ggf_aud_call
    mov rdx, [r13 + rcx*8]
    INCREF_V rdx, r8
    mov [r12 + rcx*8], rdx
    inc rcx
    jmp .ggf_aud_fill
.ggf_aud_call:
    CSTRING rdi, "gc.get_referrers"
    mov rsi, rbx
    call audit_emit_cstr1       ; err: tested below after decref
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    test r12, r12
    jns .ggf_no_audit
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ggf_no_audit:

    xor edi, edi
    call list_new
    mov [rbp - GGF_LIST], rax
    xor edi, edi
    call list_new
    mov [rbp - GGF_ALL], rax

    ; Every tracked object, in every generation.
    xor ebx, ebx
.ggf_gen_loop:
    cmp rbx, 3
    jge .ggf_have_all
    mov rdi, rbx
    mov rsi, [rbp - GGF_ALL]
    call gc_walk_generation
    inc rbx
    jmp .ggf_gen_loop
.ggf_have_all:

    mov qword [rbp - GGF_I], 0
.ggf_scan:
    mov rax, [rbp - GGF_ALL]
    mov rcx, [rbp - GGF_I]
    cmp rcx, [rax + PyListObject.ob_size]
    jge .ggf_done
    mov rax, [rax + PyListObject.ob_item]
    mov r12, [rax + rcx*8]      ; the candidate referrer
    inc qword [rbp - GGF_I]

    V_TEST_PTR r12, rax
    ja .ggf_scan
    ; The two lists this call made are not answers about anything.
    cmp r12, [rbp - GGF_LIST]
    je .ggf_scan
    cmp r12, [rbp - GGF_ALL]
    je .ggf_scan
    mov rax, [r12 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_traverse]
    test rax, rax
    jz .ggf_scan

    ; Collect its edges, then look for any of the arguments among them.
    xor edi, edi
    call list_new
    mov r13, rax
    mov rax, [gs:ThreadState.ts_gm_referents_out]
    sub rsp, 8                  ; keep rsp 16-aligned across tp_traverse
    push rax
    mov [gs:ThreadState.ts_gm_referents_out], r13
    ; The visit callback goes in r14, which is what VISIT_PTR calls -- and
    ; r14 is where the argument index lives below, so it is reloaded there.
    mov rdi, r12
    lea r14, [rel gm_visit_append]
    mov rax, [r12 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_traverse]
    call rax
    pop rax
    add rsp, 8
    mov [gs:ThreadState.ts_gm_referents_out], rax

    xor r14d, r14d              ; argument index
.ggf_arg_loop:
    cmp r14, [rbp - GGF_NARGS]
    jge .ggf_edges_done
    mov rax, [rbp - GGF_ARGS]
    mov rcx, [rax + r14*8]      ; the argument, as a Value
    xor eax, eax                ; edge index
.ggf_edge_loop:
    cmp rax, [r13 + PyListObject.ob_size]
    jge .ggf_next_arg
    mov rdx, [r13 + PyListObject.ob_item]
    cmp [rdx + rax*8], rcx
    je .ggf_hit
    inc rax
    jmp .ggf_edge_loop
.ggf_next_arg:
    inc r14
    jmp .ggf_arg_loop
.ggf_hit:
    mov rdi, [rbp - GGF_LIST]
    mov rsi, r12
    call list_append          ; err: a list built here is not being sorted
.ggf_edges_done:
    mov rdi, r13
    call obj_decref
    jmp .ggf_scan

.ggf_done:
    mov rdi, [rbp - GGF_ALL]
    call obj_decref
    mov rax, [rbp - GGF_LIST]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_mod_get_referrers

;; ============================================================================
;; gc_mod_freeze(rdi = args, rsi = nargs) -> rax = None Value
;; freeze() / unfreeze() / get_freeze_count()
;; ============================================================================
DEF_FUNC gc_mod_freeze
    test rsi, rsi
    jnz .gmf_args
    extern gc_freeze
    call gc_freeze
    RET_NONE
    leave
    ret
.gmf_args:
    SET_EXC exc_TypeError_type, "freeze() takes no arguments"
    leave
    ret
END_FUNC gc_mod_freeze

;; gc_mod_unfreeze(rdi = args, rsi = nargs) -> rax = None Value
DEF_FUNC gc_mod_unfreeze
    test rsi, rsi
    jnz .gmu_args
    extern gc_unfreeze
    call gc_unfreeze
    RET_NONE
    leave
    ret
.gmu_args:
    SET_EXC exc_TypeError_type, "unfreeze() takes no arguments"
    leave
    ret
END_FUNC gc_mod_unfreeze

;; gc_mod_get_freeze_count(rdi = args, rsi = nargs) -> rax = int Value
DEF_FUNC gc_mod_get_freeze_count
    test rsi, rsi
    jnz .gmfc_args
    extern gc_get_freeze_count
    call gc_get_freeze_count
    mov rdi, rax
    call val_from_i64
    leave
    ret
.gmfc_args:
    SET_EXC exc_TypeError_type, "get_freeze_count() takes no arguments"
    leave
    ret
END_FUNC gc_mod_get_freeze_count

;; ============================================================================
;; get_stats() -> one dict per generation
;;
;; CPython's three keys, counted per generation: how many collections have run
;; there, how many objects they freed, and how many they could not.  Nothing
;; was counted before, so the collector keeps three counters per generation
;; now and this reads them.
;; ============================================================================
GGS_LIST  equ 8
GGS_DICT  equ 16
GGS_I     equ 24
GGS_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC gc_mod_get_stats, GGS_FRAME
    push rbx
    test rsi, rsi
    jnz .gm_takes_no_get_stats
    xor edi, edi
    call list_new
    mov [rbp - GGS_LIST], rax
    mov qword [rbp - GGS_I], 0
.ggs_loop:
    cmp qword [rbp - GGS_I], 3
    jge .ggs_done
    call dict_new
    mov [rbp - GGS_DICT], rax
    mov rbx, [rbp - GGS_I]
    imul rbx, 24                ; three counters per generation

    mov rdi, [rbp - GGS_DICT]
    CSTRING rsi, "collections"
    lea rax, [rel gc_stat_counters]
    mov rdx, [rax + rbx]
    call gm_stat_put
    mov rdi, [rbp - GGS_DICT]
    CSTRING rsi, "collected"
    lea rax, [rel gc_stat_counters]
    mov rdx, [rax + rbx + 8]
    call gm_stat_put
    mov rdi, [rbp - GGS_DICT]
    CSTRING rsi, "uncollectable"
    lea rax, [rel gc_stat_counters]
    mov rdx, [rax + rbx + 16]
    call gm_stat_put

    mov rdi, [rbp - GGS_LIST]
    mov rsi, [rbp - GGS_DICT]
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - GGS_DICT]
    call obj_decref
    inc qword [rbp - GGS_I]
    jmp .ggs_loop
.ggs_done:
    mov rax, [rbp - GGS_LIST]
    pop rbx
    leave
    ret
.gm_takes_no_get_stats:
    CSTRING rdi, "gc.get_stats() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC gc_mod_get_stats

;; gm_stat_put(rdi = dict, rsi = key cstr, rdx = int64) -> void
GSP_S1    equ 8             ; spill slots, by nesting depth
GSP_FRAME equ 16            ; 0 + 8 slots + 8 pad, + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL gm_stat_put, GSP_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - GSP_S1], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    V_PACK_I64 rdx, rcx
    call dict_set_str
    mov rdi, [rbp - GSP_S1]
    call obj_decref
    pop r12
    pop rbx
    leave
    ret
END_FUNC gm_stat_put

;; ============================================================================
;; gc_mod_is_tracked(rdi = args, rsi = nargs) -> rax = bool Value
;; is_tracked(obj)
;;
;; An immediate -- an int, a float, None -- is not an object at all here, so
;; it is never tracked.  A heap object is tracked when its type asked to be
;; and it is currently in a generation list.
;; ============================================================================
DEF_FUNC gc_mod_is_tracked
    cmp rsi, 1
    jne .git_args
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .git_false                       ; an immediate is not an object at all
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .git_static
    GC_SKIP_STATIC_TYPE rdi, rax, .git_static
    cmp qword [rdi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    je .git_false
.git_true:
    RET_TRUE
    leave
    ret
.git_static:
    extern type_has_heap_twin
    call type_has_heap_twin
    test eax, eax
    jnz .git_true
.git_false:
    RET_FALSE
    leave
    ret
.git_args:
    SET_EXC exc_TypeError_type, "is_tracked() takes exactly one argument"
    leave
    ret
END_FUNC gc_mod_is_tracked

;; ============================================================================
;; gc_mod_is_finalized(rdi = args, rsi = nargs) -> rax = bool Value
;; is_finalized(obj)
;;
;; Returns True if obj is GC-tracked (has a PyGC_Head) and has already been
;; finalized (GC_PREV_MASK_FINALIZED set in PyGC_Head.gc_prev).
;; ============================================================================
DEF_FUNC gc_mod_is_finalized
    cmp rsi, 1
    jne .gif_args
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .gif_false
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .gif_false
    GC_SKIP_STATIC_TYPE rdi, rax, .gif_false
    test qword [rdi - GC_HEAD_SIZE + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    jz .gif_false
    RET_TRUE
    leave
    ret
.gif_false:
    RET_FALSE
    leave
    ret
.gif_args:
    SET_EXC exc_TypeError_type, "is_finalized() takes exactly one argument"
    xor eax, eax
    leave
    ret
END_FUNC gc_mod_is_finalized

;; ============================================================================
;; get_referents(*objs) -> everything the arguments refer to
;;
;; tp_traverse is what the collector itself walks with, so this is the same
;; walk with a different visit callback.  The callback reaches its
;; destination through a file-local global, the way gc_visit_reachable
;; reaches the sentinel it rescues into: the visit ABI is one argument.
;; ============================================================================
section .data
section .text

;; gm_visit_append(rdi = visited Value) -> void (appends to ts_gm_referents_out)
DEF_FUNC_LOCAL gm_visit_append, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [gs:ThreadState.ts_gm_referents_out]
    mov rsi, rbx
    call list_append          ; err: the caller's own list, built for this walk
    pop rbx
    leave
    ret
END_FUNC gm_visit_append

;; gc_mod_get_referents(rdi = args, rsi = nargs) -> rax = list Value
GGR_LIST  equ 8
GGR_ARGS  equ 16
GGR_NARGS equ 24
GGR_SAVED equ 32
GGR_TMP1  equ 40
GGR_TMP2  equ 48
GGR_FRAME equ 56            ; + 3 pushes = 80, 16-aligned

DEF_FUNC gc_mod_get_referents, GGR_FRAME
    push rbx
    push r12
    ; r14 is the visit callback the VISIT_* macros call through, and it is
    ; CALLEE-SAVED: writing it without saving hands the caller a different
    ; one back.  map_iternext keeps its count there, so
    ; `list(map(gc.get_referents, ...))` returned into a wild address.
    ; get_referrers beside this one saves it; this did not.
    push r14
    mov [rbp - GGR_ARGS], rdi
    mov [rbp - GGR_NARGS], rsi

    INTERP_GET rax, audit_count
    test rax, rax
    je .ggr_no_audit
    mov rdi, rsi
    call tuple_new
    mov rbx, rax
    mov r12, [rbx + PyTupleObject.ob_item]
    mov r14, [rbp - GGR_ARGS]
    xor ecx, ecx
.ggr_aud_fill:
    cmp rcx, [rbp - GGR_NARGS]
    jge .ggr_aud_call
    mov rdx, [r14 + rcx*8]
    INCREF_V rdx, r8
    mov [r12 + rcx*8], rdx
    inc rcx
    jmp .ggr_aud_fill
.ggr_aud_call:
    CSTRING rdi, "gc.get_referents"
    mov rsi, rbx
    call audit_emit_cstr1       ; err: tested below after decref
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    test r12, r12
    jns .ggr_no_audit
    xor eax, eax
    pop r14
    pop r12
    pop rbx
    leave
    ret
.ggr_no_audit:
    xor edi, edi
    call list_new
    mov [rbp - GGR_LIST], rax
    mov rax, [gs:ThreadState.ts_gm_referents_out]
    mov [rbp - GGR_SAVED], rax
    mov rax, [rbp - GGR_LIST]
    mov [gs:ThreadState.ts_gm_referents_out], rax

    xor ebx, ebx
.ggr_loop:
    cmp rbx, [rbp - GGR_NARGS]
    jge .ggr_done
    mov rax, [rbp - GGR_ARGS]
    mov r12, [rax + rbx*8]
    V_TEST_PTR r12, rax
    ja .ggr_next
    mov rax, [r12 + PyObject.ob_type]
    ; Built-in containers can hold NaN-boxed immediate Values (ints, floats,
    ; bools, None) that tp_traverse skips via VISIT_V.  Walk their entries
    ; directly so gc.get_referents([1, 3, 5]) reports all elements like CPython.
    IS_TYPE rax, list_type
    je .ggr_list
    IS_TYPE rax, tuple_type
    je .ggr_tuple
    IS_TYPE rax, dict_type
    je .ggr_dict
    IS_TYPE rax, set_type
    je .ggr_set
    lea rcx, [rel frozenset_type]
    cmp rax, rcx
    je .ggr_frozenset
    mov rax, [rax + PyTypeObject.tp_traverse]
    test rax, rax
    jz .ggr_next
    mov rdi, r12
    lea r14, [rel gm_visit_append]
    call rax
    jmp .ggr_next

.ggr_list:
    ; Mutable list: hold OBJ_LOCK across ob_size/ob_item read + INCREF_V so
    ; concurrent realloc in another thread cannot free ob_item mid-walk.
    xor r14d, r14d
.ggr_list_loop:
    OBJ_LOCK r12
    cmp r14, [r12 + PyListObject.ob_size]
    jge .ggr_list_unlock_next
    mov rax, [r12 + PyListObject.ob_item]
    test rax, rax
    jz .ggr_list_unlock_next
    mov rsi, [rax + r14 * 8]
    mov [rbp - GGR_TMP1], rsi
    INCREF_V rsi, rcx
    OBJ_UNLOCK r12
    mov rdi, [rbp - GGR_LIST]
    mov rsi, [rbp - GGR_TMP1]
    call list_append            ; err: caller-owned result list
    mov rax, [rbp - GGR_TMP1]
    DECREF_V rax, rcx
    inc r14
    jmp .ggr_list_loop
.ggr_list_unlock_next:
    OBJ_UNLOCK r12
    jmp .ggr_next

.ggr_tuple:
    ; Immutable tuple: ob_size (+24) and ob_item (+40) cannot change.
    xor r14d, r14d
.ggr_tuple_loop:
    cmp r14, [r12 + PyTupleObject.ob_size]
    jge .ggr_next
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rsi, [rax + r14 * 8]
    mov rdi, [rbp - GGR_LIST]
    call list_append            ; err: caller-owned result list
    inc r14
    jmp .ggr_tuple_loop

.ggr_dict:
    ; Mutable dict: lock across entry load + INCREF_V.  Match CPython's
    ; dict_traverse (DK_IS_UNICODE): skip keys when dk_kind != 0 (all exact str).
    xor r14d, r14d
.ggr_dict_loop:
    OBJ_LOCK r12
    cmp r14, [r12 + PyDictObject.dk_nentries]
    jge .ggr_dict_unlock_next
    imul rax, r14, DICT_ENTRY_SIZE
    add rax, [r12 + PyDictObject.entries]
    mov rcx, [rax + DictEntry.key]
    test rcx, rcx
    jz .ggr_dict_unlock_skip
    mov rdx, [rax + DictEntry.value]
    cmp dword [r12 + PyDictObject.dk_kind], 0
    jne .ggr_dict_skip_key
    mov [rbp - GGR_TMP1], rcx
    INCREF_V rcx, r8
    jmp .ggr_dict_have_key
.ggr_dict_skip_key:
    mov qword [rbp - GGR_TMP1], 0
.ggr_dict_have_key:
    mov [rbp - GGR_TMP2], rdx
    INCREF_V rdx, r8
    OBJ_UNLOCK r12
    mov rsi, [rbp - GGR_TMP1]
    test rsi, rsi
    jz .ggr_dict_append_val
    mov rdi, [rbp - GGR_LIST]
    call list_append            ; err: caller-owned result list
    mov rax, [rbp - GGR_TMP1]
    DECREF_V rax, rcx
.ggr_dict_append_val:
    mov rdi, [rbp - GGR_LIST]
    mov rsi, [rbp - GGR_TMP2]
    call list_append            ; err: caller-owned result list
    mov rax, [rbp - GGR_TMP2]
    DECREF_V rax, rcx
    inc r14
    jmp .ggr_dict_loop
.ggr_dict_unlock_skip:
    OBJ_UNLOCK r12
    inc r14
    jmp .ggr_dict_loop
.ggr_dict_unlock_next:
    OBJ_UNLOCK r12
    jmp .ggr_next

.ggr_set:
    ; Mutable set: lock across capacity/entries/key read + INCREF_V.
    xor r14d, r14d
.ggr_set_loop:
    OBJ_LOCK r12
    cmp r14, [r12 + PySetObject.capacity]
    jge .ggr_set_unlock_next
    mov rax, r14
    shl rax, 4                  ; SET_ENTRY_SIZE == 16
    add rax, [r12 + PySetObject.entries]
    mov rsi, [rax + 8]          ; SET_ENTRY_KEY == 8
    test rsi, rsi
    jz .ggr_set_unlock_skip
    mov [rbp - GGR_TMP1], rsi
    INCREF_V rsi, rcx
    OBJ_UNLOCK r12
    mov rdi, [rbp - GGR_LIST]
    mov rsi, [rbp - GGR_TMP1]
    call list_append            ; err: caller-owned result list
    mov rax, [rbp - GGR_TMP1]
    DECREF_V rax, rcx
    inc r14
    jmp .ggr_set_loop
.ggr_set_unlock_skip:
    OBJ_UNLOCK r12
    inc r14
    jmp .ggr_set_loop
.ggr_set_unlock_next:
    OBJ_UNLOCK r12
    jmp .ggr_next

.ggr_frozenset:
    xor r14d, r14d
.ggr_fset_loop:
    cmp r14, [r12 + PySetObject.capacity]
    jge .ggr_next
    mov rax, r14
    shl rax, 4                  ; SET_ENTRY_SIZE == 16
    add rax, [r12 + PySetObject.entries]
    mov rsi, [rax + 8]          ; SET_ENTRY_KEY == 8
    test rsi, rsi
    jz .ggr_fset_next
    mov rdi, [rbp - GGR_LIST]
    call list_append            ; err: caller-owned result list
.ggr_fset_next:
    inc r14
    jmp .ggr_fset_loop

.ggr_next:
    inc rbx
    jmp .ggr_loop
.ggr_done:
    mov rax, [rbp - GGR_SAVED]
    mov [gs:ThreadState.ts_gm_referents_out], rax
    mov rax, [rbp - GGR_LIST]
    pop r14
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_mod_get_referents

;; ============================================================================
;; gc_mod_set_debug(rdi = args, rsi = nargs) -> rax = None Value
;; set_debug(flags) / get_debug()
;; ============================================================================
DEF_FUNC gc_mod_set_debug
    cmp rsi, 1
    jne .gsd_args
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .idx_fail
    mov [rel gc_debug], rax
    LOAD_NONE rax
    leave
    ret
.gsd_args:
    SET_EXC exc_TypeError_type, "set_debug() takes exactly one argument"
    leave
    ret
.idx_fail:                      ; not an index: the exception is pending
    xor eax, eax
    leave
    ret
END_FUNC gc_mod_set_debug

;; gc_mod_get_debug(rdi = args, rsi = nargs) -> rax = int Value
DEF_FUNC gc_mod_get_debug
    test rsi, rsi
    jnz .ggd_args
    mov rdi, [rel gc_debug]
    call val_from_i64
    leave
    ret
.ggd_args:
    SET_EXC exc_TypeError_type, "get_debug() takes no arguments"
    leave
    ret
END_FUNC gc_mod_get_debug

;; ============================================================================
;; gc_module_create() -> the module dict
;; ============================================================================
GMC_DICT  equ 8
GMC_NAME  equ 16
GMC_MOD   equ 24
GMC_FRAME equ 32            ; + 0 pushes = 32

;; gm_add(rdi = dict, rsi = name cstr, rdx = function) -> void
GMA_FUNC  equ 8
GMA_KEY   equ 16
GMA_FRAME equ 24            ; + 3 pushes = 48

DEF_FUNC_LOCAL gm_add, GMA_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r13
    mov rsi, r12
    call builtin_func_new
    mov [rbp - GMA_FUNC], rax
    mov rdi, r12
    call str_from_cstr_heap
    mov [rbp - GMA_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - GMA_FUNC]
    call dict_set_str
    mov rdi, [rbp - GMA_KEY]
    call obj_decref
    mov rdi, [rbp - GMA_FUNC]
    call obj_decref
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gm_add

;; gm_add_kw(rdi = dict, rsi = name cstr, rdx = function) -> void
DEF_FUNC_LOCAL gm_add_kw, GMA_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r13
    mov rsi, r12
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov [rbp - GMA_FUNC], rax
    mov rdi, r12
    call str_from_cstr_heap
    mov [rbp - GMA_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - GMA_FUNC]
    call dict_set_str
    mov rdi, [rbp - GMA_KEY]
    call obj_decref
    mov rdi, [rbp - GMA_FUNC]
    call obj_decref
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gm_add_kw

;; gc_module_create() -> rax = PyModuleObject*
global gc_module_create
DEF_FUNC gc_module_create, GMC_FRAME
    call dict_new
    mov [rbp - GMC_DICT], rax

    mov rdi, rax
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_collect]
    lea rdx, [rel gc_mod_collect]
    call gm_add_kw
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_enable]
    lea rdx, [rel gc_mod_enable]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_disable]
    lea rdx, [rel gc_mod_disable]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_isenabled]
    lea rdx, [rel gc_mod_isenabled]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_get_count]
    lea rdx, [rel gc_mod_get_count]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_get_threshold]
    lea rdx, [rel gc_mod_get_threshold]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_set_threshold]
    lea rdx, [rel gc_mod_set_threshold]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_get_objects]
    lea rdx, [rel gc_mod_get_objects]
    extern dict_add_builtin_func_kw
    call dict_add_builtin_func_kw
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_is_tracked]
    lea rdx, [rel gc_mod_is_tracked]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_is_finalized]
    lea rdx, [rel gc_mod_is_finalized]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_get_referents]
    lea rdx, [rel gc_mod_get_referents]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_get_referrers]
    lea rdx, [rel gc_mod_get_referrers]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_freeze]
    lea rdx, [rel gc_mod_freeze]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_unfreeze]
    lea rdx, [rel gc_mod_unfreeze]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_get_freeze_count]
    lea rdx, [rel gc_mod_get_freeze_count]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_get_stats]
    lea rdx, [rel gc_mod_get_stats]
    call gm_add

    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_set_debug]
    lea rdx, [rel gc_mod_set_debug]
    call gm_add
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_get_debug]
    lea rdx, [rel gc_mod_get_debug]
    call gm_add

    ; The five DEBUG_* flags, with CPython's values.
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_d_stats]
    mov edx, GC_DEBUG_STATS
    call gm_add_int
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_d_coll]
    mov edx, GC_DEBUG_COLLECTABLE
    call gm_add_int
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_d_uncoll]
    mov edx, GC_DEBUG_UNCOLLECTABLE
    call gm_add_int
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_d_saveall]
    mov edx, GC_DEBUG_SAVEALL
    call gm_add_int
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_d_leak]
    mov edx, GC_DEBUG_LEAK
    call gm_add_int

    ; gc.garbage and gc.callbacks.  Nothing is declared uncollectable, so
    ; only DEBUG_SAVEALL, or the program itself, puts anything in garbage.
    ; The collector reads both lists by pointer and holds a reference of its
    ; own to each: a program may delete or rebind the module's.
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_garbage]
    call gm_add_empty_list
    mov [rel gc_garbage_list], rax
    mov rdi, [rbp - GMC_DICT]
    lea rsi, [rel gm_n_callbacks]
    call gm_add_empty_list
    mov [rel gc_callbacks_list], rax

    ; And the module object around it, as every builtin module does.
    lea rdi, [rel gm_n_gc]
    call str_from_cstr_heap
    mov [rbp - GMC_NAME], rax
    mov rdi, rax
    mov rsi, [rbp - GMC_DICT]
    extern module_new
    call module_new
    mov [rbp - GMC_MOD], rax
    mov rdi, [rbp - GMC_NAME]
    call obj_decref             ; module_new took its own
    mov rdi, [rbp - GMC_DICT]
    call obj_decref
    mov rax, [rbp - GMC_MOD]
    leave
    ret
END_FUNC gc_module_create

;; ============================================================================
;; gc_dump_shutdown_stats() -> nothing
;;
;; What CPython says at exit about a gc.garbage that is not empty: a
;; ResourceWarning with the count and, under DEBUG_UNCOLLECTABLE, the objects.
;; DEBUG_SAVEALL says nothing, since that puts ordinary garbage in the list.
;; ============================================================================
GDS_ARGS  equ 32                ; four Values: message, category, file, line
GDS_REPR  equ 40
GDS_FRAME equ 40                ; + 1 push = 48, 16-aligned
global gc_dump_shutdown_stats
DEF_FUNC gc_dump_shutdown_stats, GDS_FRAME
    push rbx
    mov rbx, [rel gc_garbage_list]
    test rbx, rbx
    jz .gds_out
    cmp qword [rbx + PyListObject.ob_size], 0
    je .gds_out
    test qword [rel gc_debug], GC_DEBUG_SAVEALL
    jnz .gds_out

    extern cew_lookup_warn_explicit
    call cew_lookup_warn_explicit
    test rax, rax
    jz .gds_list
    mov [rbp - GDS_REPR], rax   ; borrowed, until the call is made
    TS_LEA rdi, ts_errbuf
    CSTRING rsi, "gc: "
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyListObject.ob_size]
    extern msg_append_i64
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, " uncollectable objects at shutdown"
    call rbt_append_cstr
    test qword [rel gc_debug], GC_DEBUG_UNCOLLECTABLE
    jnz .gds_have_msg
    mov rdi, rax
    CSTRING rsi, "; use gc.set_debug(gc.DEBUG_UNCOLLECTABLE) to list them"
    call rbt_append_cstr
.gds_have_msg:
    TS_LEA rdi, ts_errbuf
    call str_from_cstr_heap
    mov [rbp - GDS_ARGS], rax
    extern exc_ResourceWarning_type
    lea rax, [rel exc_ResourceWarning_type]
    mov [rbp - GDS_ARGS + 8], rax
    lea rdi, [rel gm_n_gc]
    call str_from_cstr_heap
    mov [rbp - GDS_ARGS + 16], rax
    mov rax, V_INT(0)
    mov [rbp - GDS_ARGS + 24], rax
    mov rdi, [rbp - GDS_REPR]
    lea rsi, [rbp - GDS_ARGS]
    mov edx, 4
    extern obj_call_n
    call obj_call_n
    ERR_NULL .gds_warned        ; a warning made an error, reported below
    DECREF_V rax, rcx
.gds_warned:
    mov rdi, [rbp - GDS_ARGS]
    call obj_decref
    mov rdi, [rbp - GDS_ARGS + 16]
    call obj_decref
    xor edi, edi
    call gds_report

.gds_list:
    test qword [rel gc_debug], GC_DEBUG_UNCOLLECTABLE
    jz .gds_out
    mov rdi, rbx
    extern obj_repr
    call obj_repr
    ERR_NULL .gds_bad_repr
    mov [rbp - GDS_REPR], rax
    CSTRING rdi, "      "
    call str_from_cstr_heap
    mov [rbp - GDS_ARGS], rax
    mov rdi, rax
    mov rsi, [rbp - GDS_REPR]
    extern str_concat
    call str_concat             ; err: reported below
    mov [rbp - GDS_ARGS + 8], rax
    mov rdi, [rbp - GDS_ARGS]
    call obj_decref
    mov rdi, [rbp - GDS_REPR]
    call obj_decref
    mov rdi, [rbp - GDS_ARGS + 8]
    test rdi, rdi
    jz .gds_bad_repr
    extern main_write_stderr_line
    call main_write_stderr_line
    mov rdi, [rbp - GDS_ARGS + 8]
    call obj_decref
    xor ebx, ebx
.gds_bad_repr:
    mov rdi, rbx
    call gds_report
.gds_out:
    pop rbx
    leave
    ret
END_FUNC gc_dump_shutdown_stats

;; ============================================================================
;; gds_report(rdi = the object at fault, or 0) -> nothing
;; Hand the pending exception, if there is one, to the unraisable hook.
;; ============================================================================
DEF_FUNC_LOCAL gds_report
    cmp qword [gs:ThreadState.current_exception], 0
    je .gdr_out
    mov rsi, rdi
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    push rdi
    sub rsp, 8
    extern traceback_print_unraisable
    call traceback_print_unraisable
    add rsp, 8
    pop rdi
    call obj_decref
.gdr_out:
    leave
    ret
END_FUNC gds_report

;; gm_add_empty_list(rdi = dict, rsi = name cstr) -> rax = PyListObject*, a
;; reference of the caller's own besides the dict's
GME_LIST  equ 8
GME_KEY   equ 16
GME_FRAME equ 32            ; + 2 pushes = 48, 16-aligned

DEF_FUNC_LOCAL gm_add_empty_list, GME_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    xor edi, edi
    call list_new
    mov [rbp - GME_LIST], rax
    mov rdi, r12
    call str_from_cstr_heap
    mov [rbp - GME_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - GME_LIST]
    call dict_set_str
    mov rdi, [rbp - GME_KEY]
    call obj_decref
    mov rax, [rbp - GME_LIST]
    pop r12
    pop rbx
    leave
    ret
END_FUNC gm_add_empty_list

;; gm_add_int(rdi = dict, rsi = name cstr, rdx = value) -> void
GMI_KEY   equ 8
GMI_VAL   equ 16
GMI_FRAME equ 32            ; + 2 pushes = 48

DEF_FUNC_LOCAL gm_add_int, GMI_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rdx
    call val_from_i64
    mov [rbp - GMI_VAL], rax
    mov rdi, r12
    call str_from_cstr_heap
    mov [rbp - GMI_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - GMI_VAL]
    call dict_set_str
    mov rdi, [rbp - GMI_KEY]
    call obj_decref
    mov rdi, [rbp - GMI_VAL]
    DECREF_V rdi, rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC gm_add_int

section .rodata
gm_n_collect:       db "collect", 0
gm_n_enable:        db "enable", 0
gm_n_disable:       db "disable", 0
gm_n_isenabled:     db "isenabled", 0
gm_n_get_count:     db "get_count", 0
gm_n_get_threshold: db "get_threshold", 0
gm_n_set_threshold: db "set_threshold", 0
gm_n_garbage:       db "garbage", 0
gm_n_callbacks:     db "callbacks", 0
gm_n_get_objects:   db "get_objects", 0
gm_n_is_tracked:    db "is_tracked", 0
gm_n_is_finalized:  db "is_finalized", 0
gm_n_get_referents: db "get_referents", 0
gm_n_get_referrers: db "get_referrers", 0
gm_n_freeze:        db "freeze", 0
gm_n_unfreeze:      db "unfreeze", 0
gm_n_get_freeze_count: db "get_freeze_count", 0
gm_n_get_stats:     db "get_stats", 0
gm_n_set_debug:     db "set_debug", 0
gm_n_get_debug:     db "get_debug", 0
gm_n_d_stats:       db "DEBUG_STATS", 0
gm_n_d_coll:        db "DEBUG_COLLECTABLE", 0
gm_n_d_uncoll:      db "DEBUG_UNCOLLECTABLE", 0
gm_n_d_saveall:     db "DEBUG_SAVEALL", 0
gm_n_d_leak:        db "DEBUG_LEAK", 0
gm_n_gc:            db "gc", 0
