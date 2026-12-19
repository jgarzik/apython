; heap_twin.asm - static types that stand where CPython has a heap type.
;
; CPython makes these with PyType_FromModuleAndSpec, and it shows: in
; `__flags__`, and in gc.is_tracked(), which a heap type answers True.

%include "macros.inc"
%include "object.inc"

section .text

;; type_has_heap_twin(rdi = a type) -> eax = 1 if CPython's is a heap type and
;;   this one is static, else 0
;; Keeps all but rax and rdx.
;; ABI: leaf
DEF_FUNC_BARE type_has_heap_twin
    lea rdx, [rel heap_twins]
.next:
    mov rax, [rdx]
    add rdx, 8
    test rax, rax
    jz .done
    cmp rax, rdi
    jne .next
    mov eax, 1
.done:
    ret
END_FUNC type_has_heap_twin

section .rodata
align 8
heap_twins:
extern array_type
    dq array_type
extern bytesiobuf_type
    dq bytesiobuf_type
extern csv_dialect_type
    dq csv_dialect_type
extern csv_reader_type
    dq csv_reader_type
extern csv_writer_type
    dq csv_writer_type
extern curses_panel_type
    dq curses_panel_type
extern deque_iter_type
    dq deque_iter_type
extern deque_rev_iter_type
    dq deque_rev_iter_type
extern deque_type
    dq deque_type
extern direntry_type
    dq direntry_type
extern et_element_type
    dq et_element_type
extern et_treebuilder_type
    dq et_treebuilder_type
extern et_xmlparser_type
    dq et_xmlparser_type
extern exc_ExceptionGroup_type
    dq exc_ExceptionGroup_type
extern islice_type
    dq islice_type
extern json_encoder_type
    dq json_encoder_type
extern json_scanner_type
    dq json_scanner_type
extern lru_cache_type
    dq lru_cache_type
extern partial_type
    dq partial_type
extern pickler_type
    dq pickler_type
extern profiler_entry_type
    dq profiler_entry_type
extern profiler_subentry_type
    dq profiler_subentry_type
extern profiler_type
    dq profiler_type
extern sched_param_type
    dq sched_param_type
extern semlock_type
    dq semlock_type
extern simplequeue_type
    dq simplequeue_type
extern sre_match_type
    dq sre_match_type
extern sre_pattern_type
    dq sre_pattern_type
extern sre_scanner_type
    dq sre_scanner_type
extern stat_result_type
    dq stat_result_type
extern statvfs_result_type
    dq statvfs_result_type
extern struct_group_type
    dq struct_group_type
extern struct_passwd_type
    dq struct_passwd_type
extern struct_siginfo_type
    dq struct_siginfo_type
extern struct_spwd_type
    dq struct_spwd_type
extern struct_time_type
    dq struct_time_type
extern struct_type
    dq struct_type
extern terminal_size_type
    dq terminal_size_type
extern thread_local_type
    dq thread_local_type
extern thread_lock_type
    dq thread_lock_type
extern thread_rlock_type
    dq thread_rlock_type
extern times_result_type
    dq times_result_type
extern uname_result_type
    dq uname_result_type
extern unpickler_type
    dq unpickler_type
extern waitid_result_type
    dq waitid_result_type
extern zoneinfo_type
    dq zoneinfo_type
    dq 0
