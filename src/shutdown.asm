; shutdown.asm - what the interpreter does on its way out, before it starts
; taking itself apart.
;
; CPython's Py_FinalizeEx begins with two calls into Python, in this order:
; threading._shutdown(), which waits for every non-daemon thread to finish,
; and atexit's callbacks.  Both run while the interpreter is still whole.
; Then finalization proper starts, and from that moment no other thread may
; run Python again: gil_finalizing makes the main thread keep the GIL for
; good and parks anyone else who asks for it (src/gil.asm).
;
; Neither module is imported for the purpose.  A program that never imported
; threading has no threads to wait for, and one that never imported atexit
; registered nothing.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern dict_get
extern dict_del_opt
extern sys_modules_dict
extern module_type
extern str_type
extern str_from_cstr_heap
extern ap_strcmp
extern list_new
extern list_append
extern gc_collect_gen
extern obj_decref
extern obj_dealloc
extern obj_call_n
extern traceback_print
extern fileobj_flush_std
extern gil_finalizing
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
    mov rdi, [rel sys_modules_dict]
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
    lea rcx, [rel module_type]
    cmp [rax + PyObject.ob_type], rcx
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
;; interp_shutdown() -> nothing
;;
;; Wait for the non-daemon threads, run the atexit callbacks, then close the
;; GIL to every thread but this one.  Called once, by main, before
;; finalization begins.
;; ============================================================================
global interp_shutdown
DEF_FUNC interp_shutdown
    lea rdi, [rel sd_threading]
    lea rsi, [rel sd_shutdown]
    call shutdown_call
    lea rdi, [rel sd_atexit]
    lea rsi, [rel sd_run_exitfuncs]
    call shutdown_call
    extern faulthandler_shutdown
    call faulthandler_shutdown
    extern native_asyncio_clear_running_loop
    call native_asyncio_clear_running_loop
    mov qword [rel gil_finalizing], 1
    cmp byte [rel rt_threaded], 0
    je .sd_done
    ; Park every live daemon thread permanently at STW safepoints (any thread
    ; already detached will park on reattach when it sees gil_finalizing == 1),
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
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .skm_no
    lea rbx, [rdi + PyStrObject.data]
    mov rdi, rbx
    lea rsi, [rel sd_sys]
    call ap_strcmp
    test eax, eax
    jz .skm_yes
    mov rdi, rbx
    lea rsi, [rel sd_builtins]
    call ap_strcmp
    test eax, eax
    jz .skm_yes
    mov rdi, rbx
    lea rsi, [rel sd_dunder_builtins]
    call ap_strcmp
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
;; interp_finalize_modules(rdi = main globals dict or 0) -> nothing
;;
;; Tear down __main__ first and run a full GC while all other modules
;; (logging, io, codecs, sys, builtins) are still intact, then drop all
;; remaining non-core modules from sys.modules and run a second full GC while
;; sys and builtins remain intact.  Matches CPython's two-stage module
;; finalization so __del__ on module globals (including cyclic graphs and
;; SystemExit exits) runs cleanly.
;; ============================================================================
IFM_GLOB  equ 8
IFM_LIST  equ 16
IFM_I     equ 24
IFM_N     equ 32
IFM_FRAME equ 40            ; + 1 push = 48, 16-aligned
global interp_finalize_modules
DEF_FUNC interp_finalize_modules, IFM_FRAME
    push rbx
    mov [rbp - IFM_GLOB], rdi

    ; Stage 1: remove "__main__" from sys.modules, drop main's globals dict,
    ; and collect so __main__ finalizers still see every imported module.
    mov rbx, [rel sys_modules_dict]
    test rbx, rbx
    jz .ifm_drop_glob
    lea rdi, [rel sd_main]
    call str_from_cstr_heap
    test rax, rax
    jz .ifm_drop_glob
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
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
    mov rbx, [rel sys_modules_dict]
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
    mov rdi, [rel sys_modules_dict]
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
.ifm_done:
    pop rbx
    leave
    ret
END_FUNC interp_finalize_modules

section .rodata
sd_threading:       db "threading", 0
sd_shutdown:        db "_shutdown", 0
sd_atexit:          db "atexit", 0
sd_run_exitfuncs:   db "_run_exitfuncs", 0
sd_main:            db "__main__", 0
sd_sys:             db "sys", 0
sd_builtins:        db "builtins", 0
sd_dunder_builtins: db "__builtins__", 0
