; shutdown.asm - what the interpreter does on its way out, before it starts
; taking itself apart.
;
; CPython's Py_FinalizeEx begins with two calls into Python, in this order:
; threading._shutdown(), which waits for every non-daemon thread to finish,
; and atexit's callbacks.  Both run while the interpreter is still whole.
; Then finalization proper starts, and from that moment no other thread may
; run Python again: rt_finalizing makes the main thread keep the GIL for
; good and parks anyone else who asks for it (src/attach.asm).
;
; Neither module is imported for the purpose.  A program that never imported
; threading has no threads to wait for, and one that never imported atexit
; registered nothing.

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "threadstate.inc"


extern dict_get
extern dict_set_str
extern dict_del_opt
extern sys_module_obj
extern module_type
extern str_type
extern str_from_cstr_heap
extern str_data_cmp
extern list_new
extern list_append
extern gc_collect_gen
extern obj_decref
extern obj_call_n
extern traceback_print
extern fileobj_flush_std
extern rt_finalizing
extern rt_threaded
extern stw_stop_world
extern stw_start_world

section .text

;; ============================================================================
;; shutdown_call(rdi = module name, rsi = function name) -> nothing
;;
;; If sys.modules holds a module of that name with that function, call it
;; with no arguments.  An exception it lets out is reported and dropped:
;; there is nothing above this to propagate to.
;; ============================================================================
SC_FN    equ 8                  ; the function name, then the function
SC_NAME  equ 16                 ; a name str being looked up
SC_MOD   equ 24                 ; the module, borrowed
SC_FRAME equ 32                 ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL shutdown_call, SC_FRAME
    mov [rbp - SC_FN], rsi
    call str_from_cstr_heap
    mov [rbp - SC_NAME], rax
    xor eax, eax
    INTERP_GET rdi, sys_modules
    test rdi, rdi
    jz .sc_have_mod
    mov rsi, [rbp - SC_NAME]
    call dict_get           ; err: borrowed; a failure is reported at .sc_raised, once the name is released
.sc_have_mod:
    mov [rbp - SC_MOD], rax
    mov rdi, [rbp - SC_NAME]
    call obj_decref

    mov rax, [rbp - SC_MOD]
    test rax, rax
    jz .sc_raised               ; absent, or sys.modules could not be searched
    V_TEST_PTR rax, rcx
    ja .sc_out
    IS_OBJ_TYPE rax, module_type
    jne .sc_out                 ; sys.modules may hold anything

    mov rdi, [rbp - SC_FN]
    call str_from_cstr_heap
    mov [rbp - SC_NAME], rax
    mov rdi, [rbp - SC_MOD]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get           ; err: owned; a failure is reported at .sc_raised, once the name is released
    mov [rbp - SC_FN], rax
    mov rdi, [rbp - SC_NAME]
    call obj_decref
    cmp qword [rbp - SC_FN], 0
    je .sc_raised

    mov rdi, [rbp - SC_FN]
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: .sc_raised, after the release
    mov [rbp - SC_NAME], rax    ; the result, or NULL
    mov rdi, [rbp - SC_FN]
    DECREF_V rdi, rcx
    mov rdi, [rbp - SC_NAME]
    test rdi, rdi
    jz .sc_raised
    DECREF_V rdi, rcx
    jmp .sc_out

.sc_raised:
    cmp qword [gs:ThreadState.current_exception], 0
    je .sc_out
    call fileobj_flush_std
    mov rdi, [gs:ThreadState.current_exception]
    call traceback_print
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.sc_out:
    mov rdi, [rbp - SC_MOD]
    XDECREF_V rdi, rcx
    leave
    ret
END_FUNC shutdown_call

;; ============================================================================
;; subinterp_run_shutdown_hooks() -> nothing
;;
;; Run per-interpreter shutdown hooks (threading._shutdown and
;; atexit._run_exitfuncs) if those modules were loaded in the current
;; subinterpreter's sys.modules.
;; ============================================================================
DEF_FUNC subinterp_run_shutdown_hooks
    lea rdi, [rel sd_threading]
    lea rsi, [rel sd_shutdown]
    call shutdown_call
    lea rdi, [rel sd_atexit]
    lea rsi, [rel sd_run_exitfuncs]
    call shutdown_call
    leave
    ret
END_FUNC subinterp_run_shutdown_hooks

;; ============================================================================
;; interp_shutdown() -> nothing
;;
;; Wait for the non-daemon threads, run the atexit callbacks, shut down any
;; un-destroyed subinterpreters, then close the GIL to every thread but this
;; one.  Called once, by main, before finalization begins.
;; ============================================================================
global interp_shutdown
DEF_FUNC interp_shutdown
    lea rdi, [rel sd_threading]
    lea rsi, [rel sd_shutdown]
    call shutdown_call
    lea rdi, [rel sd_impcore]
    lea rsi, [rel sd_atexit_run]
    call shutdown_call
    extern xx_shutdown_all
    call xx_shutdown_all
    extern faulthandler_shutdown
    call faulthandler_shutdown
    extern signal_fini
    call signal_fini
    extern native_asyncio_clear_running_loop
    call native_asyncio_clear_running_loop
    mov qword [rel rt_finalizing], 1
    cmp byte [rel rt_threaded], 0
    je .sd_done
    ; Park every live daemon thread permanently at STW safepoints (any thread
    ; already detached will park on reattach when it sees rt_finalizing == 1),
    ; then release stw_mutex and drop back to single-threaded teardown so final
    ; GC and deallocation run without contending or deadlocking.
    call stw_stop_world
    call stw_start_world
    mov byte [rel rt_threaded], 0
.sd_done:
    leave
    ret
END_FUNC interp_shutdown

;; ============================================================================
;; sd_keep_module(rdi = key Value) -> eax = 1 if key is "sys", "builtins", or
;;   "__builtins__", 0 otherwise
;; ============================================================================
DEF_FUNC_LOCAL sd_keep_module, 8        ; + 1 push = 16, 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .skm_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .skm_no
    lea rbx, [rdi + PyStrObject.data]
    mov rdi, rbx
    lea rsi, [rel sd_sys]
    call str_data_cmp
    test eax, eax
    jz .skm_yes
    mov rdi, rbx
    lea rsi, [rel sd_builtins]
    call str_data_cmp
    test eax, eax
    jz .skm_yes
    mov rdi, rbx
    lea rsi, [rel sd_dunder_builtins]
    call str_data_cmp
    test eax, eax
    jz .skm_yes
.skm_no:
    xor eax, eax
    pop rbx
    leave
    ret
.skm_yes:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC sd_keep_module

;; ============================================================================
;; sd_clear_sys_attr(rdi = sys dict, rsi = attr cstr) -> nothing
;; Set sys.<attr> = None during shutdown (ignoring OOM / errors).
;; ============================================================================
SCSA_DICT equ 8
SCSA_KEY  equ 16
SCSA_FRAME equ 16           ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sd_clear_sys_attr, SCSA_FRAME
    mov [rbp - SCSA_DICT], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    test rax, rax
    jz .scsa_done
    mov [rbp - SCSA_KEY], rax
    mov rdi, [rbp - SCSA_DICT]
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str           ; err: cleared below if OOM
    mov rdi, [rbp - SCSA_KEY]
    call obj_decref
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .scsa_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.scsa_done:
    leave
    ret
END_FUNC sd_clear_sys_attr

;; ============================================================================
;; interp_finalize_modules(rdi = main globals dict or 0) -> nothing
;;
;; Match CPython's Py_FinalizeEx / finalize_modules ordering:
;; 0. Run a full GC while __main__ and sys.meta_path are still live (reclaiming
;;    pre-existing garbage and promoting live __main__ graphs like
;;    TextIOWrapper -> BufferedReader -> FileIO into gen2 in BFS outer-to-inner
;;    order so wrappers finalize before their raw streams).
;; 0.5 Disable new imports (set sys.meta_path/path/path_hooks/last_* to None
;;    and set interp_imports_disabled = 1) so shutdown finalizers cannot
;;    re-import and re-execute cleared modules.
;; 1. Remove "__main__" from sys.modules, drop main's globals dict, and collect
;;    while all imported modules (logging, io, codecs, sys, builtins) are intact.
;; 2. Remove all remaining non-core modules from sys.modules (keeping sys and
;;    builtins alive) and collect again so cyclic imported modules finalize.
;; ============================================================================
IFM_GLOB  equ 8
IFM_LIST  equ 16
IFM_I     equ 24
IFM_N     equ 32
IFM_WR    equ 40            ; weakref to __main__ module (for Stage 3 if stashed)
IFM_FRAME equ 56            ; + 1 push = 64, 16-aligned
global interp_finalize_modules
DEF_FUNC interp_finalize_modules, IFM_FRAME
    push rbx
    mov [rbp - IFM_GLOB], rdi
    mov qword [rbp - IFM_WR], 0

    ; Flush any deferred QSBR-retired objects before final GC.
    extern ic_qsbr_flush
    call ic_qsbr_flush
    ; Pre-teardown GC while __main__ and sys.meta_path are still intact.
    mov edi, 2
    call gc_collect_gen
    ; Reported here, while the warnings module can still be imported.
    extern gc_dump_shutdown_stats
    call gc_dump_shutdown_stats

    ; Disable new imports (matching CPython's finalize_modules_delete_special)
    ; so __del__ finalizers cannot re-execute module bodies once modules are
    ; removed from sys.modules.
    mov qword [rel interp_imports_disabled], 1
    mov rbx, [rel sys_module_obj]
    test rbx, rbx
    jz .ifm_stage1
    mov rbx, [rbx + PyModuleObject.mod_dict]
    test rbx, rbx
    jz .ifm_stage1
    mov rdi, rbx
    lea rsi, [rel sd_meta_path]
    call sd_clear_sys_attr
    mov rdi, rbx
    lea rsi, [rel sd_path]
    call sd_clear_sys_attr
    mov rdi, rbx
    lea rsi, [rel sd_path_hooks]
    call sd_clear_sys_attr
    mov rdi, rbx
    lea rsi, [rel sd_last_exc]
    call sd_clear_sys_attr
    mov rdi, rbx
    lea rsi, [rel sd_last_type]
    call sd_clear_sys_attr
    mov rdi, rbx
    lea rsi, [rel sd_last_value]
    call sd_clear_sys_attr
    mov rdi, rbx
    lea rsi, [rel sd_last_traceback]
    call sd_clear_sys_attr

.ifm_stage1:
    ; Stage 1: take a weakref to __main__ (so Stage 3 can detect if user code
    ; stashed __main__ on builtins/sys), remove "__main__" from sys.modules,
    ; drop main's globals dict, and collect while imported modules are intact.
    INTERP_GET rbx, sys_modules
    test rbx, rbx
    jz .ifm_drop_glob
    lea rdi, [rel sd_main]
    call str_from_cstr_heap
    test rax, rax
    jz .ifm_drop_glob
    push rax
    sub rsp, 8
    ; Grab weakref to __main__ module before removing it from sys.modules.
    mov rdi, rbx
    mov rsi, rax
    call dict_get               ; err: cleared/ignored on shutdown
    test rax, rax
    jz .ifm_no_main_wr
    V_TEST_PTR rax, rcx
    ja .ifm_no_main_wr
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rcx, [rdi + PyObject.ob_type]
    IS_TYPE rcx, module_type
    jne .ifm_drop_main_mod
    extern weakref_make_shared
    call weakref_make_shared
    mov [rbp - IFM_WR], rax
.ifm_drop_main_mod:
    mov rdi, [rsp + 8]
    call obj_decref
    add rsp, 16
.ifm_no_main_wr:
    mov rdi, rbx
    mov rsi, [rsp + 8]
    call dict_del_opt           ; err: absent key returns -1 quietly
    add rsp, 8
    pop rdi
    call obj_decref
.ifm_drop_glob:
    mov rdi, [rbp - IFM_GLOB]
    test rdi, rdi
    jz .ifm_gc1
    mov qword [rbp - IFM_GLOB], 0
    call obj_decref
.ifm_gc1:
    mov edi, 2
    call gc_collect_gen

    ; Stage 2: remove every remaining non-core module from sys.modules
    ; (keeping sys and builtins alive) and collect again so cyclic imported
    ; modules run their __del__ finalizers while print/sys still work.
    INTERP_GET rbx, sys_modules
    test rbx, rbx
    jz .ifm_done
    xor edi, edi
    call list_new
    test rax, rax
    jz .ifm_gc2
    mov [rbp - IFM_LIST], rax

    mov rax, [rbx + PyDictObject.dk_nentries]
    mov [rbp - IFM_N], rax
    mov qword [rbp - IFM_I], 0
.ifm_scan:
    mov rcx, [rbp - IFM_I]
    cmp rcx, [rbp - IFM_N]
    jae .ifm_del_init
    imul rax, rcx, DICT_ENTRY_SIZE
    add rax, [rbx + PyDictObject.entries]
    mov rdi, [rax + DictEntry.key]
    test rdi, rdi
    jz .ifm_scan_next
    push rdi
    sub rsp, 8
    call sd_keep_module
    mov ecx, eax
    add rsp, 8
    pop rsi
    test ecx, ecx
    jnz .ifm_scan_next
    mov rdi, [rbp - IFM_LIST]
    call list_append            ; err: OOM during shutdown skips remaining keys cleanly
.ifm_scan_next:
    inc qword [rbp - IFM_I]
    jmp .ifm_scan

.ifm_del_init:
    mov rax, [rbp - IFM_LIST]
    mov rcx, [rax + PyListObject.ob_size]
    mov [rbp - IFM_N], rcx
    mov qword [rbp - IFM_I], 0
.ifm_del_loop:
    mov rcx, [rbp - IFM_I]
    cmp rcx, [rbp - IFM_N]
    jae .ifm_del_done
    mov rax, [rbp - IFM_LIST]
    mov rax, [rax + PyListObject.ob_item]
    mov rsi, [rax + rcx * 8]
    INTERP_GET rdi, sys_modules
    call dict_del_opt           ; err: cleared below if key __eq__ raised
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ifm_del_next
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ifm_del_next:
    inc qword [rbp - IFM_I]
    jmp .ifm_del_loop

.ifm_del_done:
    mov rdi, [rbp - IFM_LIST]
    call obj_decref
.ifm_gc2:
    mov edi, 2
    call gc_collect_gen

    ; Stage 3: if __main__ survived Stage 1 & Stage 2 (e.g. stashed on
    ; builtins/sys as in ShutdownTest.test_cleanup), clear its non-dunder
    ; entries to None and collect while builtins and sys.stdout are still live.
    mov rdi, [rbp - IFM_WR]
    test rdi, rdi
    jz .ifm_done
    extern ref_deref
    call ref_deref
    LOAD_NONE rcx
    cmp rax, rcx
    je .ifm_drop_wr
    V_TEST_PTR rax, rcx
    ja .ifm_drop_wr
    mov [rbp - IFM_GLOB], rax   ; owned ref to surviving __main__ module
    mov rbx, [rax + PyModuleObject.mod_dict]
    test rbx, rbx
    jz .ifm_wipe_done
    mov qword [rbp - IFM_I], 0
.ifm_wipe_main:
    mov rcx, [rbp - IFM_I]
    cmp rcx, [rbx + PyDictObject.dk_nentries]
    jae .ifm_wipe_done
    inc qword [rbp - IFM_I]
    imul rax, rcx, DICT_ENTRY_SIZE
    add rax, [rbx + PyDictObject.entries]
    mov rdi, [rax + DictEntry.key]
    test rdi, rdi
    jz .ifm_wipe_main
    V_TEST_PTR rdi, rdx
    ja .ifm_wipe_main
    IS_OBJ_TYPE rdi, str_type
    jne .ifm_wipe_main
    ; Skip dunder names (__builtins__, __name__, etc.) so __del__ still sees builtins.
    cmp word [rdi + PyStrObject.data], '__'
    je .ifm_wipe_main
    mov rdx, [rax + DictEntry.value]
    LOAD_NONE r8
    cmp rdx, r8
    je .ifm_wipe_main
    ; Set entry to None (decrefs old value, running __del__ while builtins live).
    mov rsi, rdi
    mov rdi, rbx
    mov rdx, r8
    call dict_set_str           ; err: clear any exception during shutdown
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ifm_wipe_main
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .ifm_wipe_main
.ifm_wipe_done:
    mov rdi, [rbp - IFM_GLOB]
    mov qword [rbp - IFM_GLOB], 0
    call obj_decref
    mov edi, 2
    call gc_collect_gen
.ifm_drop_wr:
    mov rdi, [rbp - IFM_WR]
    mov qword [rbp - IFM_WR], 0
    call obj_decref
.ifm_done:
    pop rbx
    leave
    ret
END_FUNC interp_finalize_modules

section .rodata
sd_threading:       db "threading", 0
sd_shutdown:        db "_shutdown", 0
sd_impcore:         db "_impcore", 0
sd_atexit_run:      db "_atexit_run", 0
sd_atexit:          db "atexit", 0
sd_run_exitfuncs:   db "_run_exitfuncs", 0
sd_main:            db "__main__", 0
sd_sys:             db "sys", 0
sd_builtins:        db "builtins", 0
sd_dunder_builtins: db "__builtins__", 0
sd_meta_path:       db "meta_path", 0
sd_path:            db "path", 0
sd_path_hooks:      db "path_hooks", 0
sd_last_exc:        db "last_exc", 0
sd_last_type:       db "last_type", 0
sd_last_value:      db "last_value", 0
sd_last_traceback:  db "last_traceback", 0

section .bss
alignb 8
global interp_imports_disabled
interp_imports_disabled: resq 1
global rt_shutdown_done
rt_shutdown_done: resb 1
