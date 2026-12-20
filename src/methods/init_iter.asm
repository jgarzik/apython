; init_iter.asm - the builtin iterators' tp_dict, built from one table
;
; Every builtin iterator type has tp_iternext and tp_iter slots; this file
; exposes __iter__ and __next__ (plus pickle helpers where supported) in each
; type's tp_dict so attribute lookup and hasattr() find them (as heapq.py's
; `next = it.__next__` and inspect.py's `iter(lines).__next__` require).
;
; Driven from one table rather than open-coded per-type blocks (on the model of
; set_add_operator_methods in init.asm) so every type consistently runs
; type_stamp_methods.
;
; The thunks themselves are DEF_DUNDER_ITER / DEF_DUNDER_NEXT in
; methods/object.asm, beside every other dunder generator -- a NASM macro does
; not cross a file boundary.  Both read the DEFINING type's slot, so a subclass
; that defines __next__ does not re-dispatch into itself.

%include "macros.inc"
%include "object.inc"

extern dict_new
extern add_method_to_dict_checked
extern dict_add_builtin_func
extern type_stamp_methods

extern mn___iter__
extern mn___next__
extern mn___reduce__
extern mn___setstate__
extern mn___length_hint__

;; ============================================================================
;; iter_types_init() -> nothing; every builtin iterator gains a tp_dict
;;
;; Called from methods_init, after the types it names are all in place.  A
;; type that already HAS a tp_dict is left alone and given its two entries in
;; the block that built it -- scandir_iter_type is the one, and building a
;; second dict here would drop close/__enter__/__exit__ on the floor.
;; ============================================================================
ITI_IDX   equ 8
ITI_DICT  equ 16
ITI_FRAME equ 40            ; + 1 push = 48, 16-aligned

global iter_types_init
DEF_FUNC iter_types_init, ITI_FRAME
    push rbx
    mov qword [rbp - ITI_IDX], 0

.iti_loop:
    mov rax, [rbp - ITI_IDX]
    cmp rax, ITER_TYPE_COUNT
    jge .iti_done

    imul rax, rax, ITER_ROW_SIZE
    lea rbx, [rel iter_type_table]
    add rbx, rax

    call dict_new
    mov [rbp - ITI_DICT], rax

    mov rdi, rax
    lea rsi, [rel mn___iter__]
    mov rdx, [rbx + ITER_ROW_ITER]
    call dict_add_builtin_func

    mov rdi, [rbp - ITI_DICT]
    lea rsi, [rel mn___next__]
    mov rdx, [rbx + ITER_ROW_NEXT]
    call dict_add_builtin_func

    ; The pickle half, for the rows that have one.  A 0 means this iterator
    ; cannot be rebuilt from its state and CPython refuses to pickle it too.
    mov rdx, [rbx + ITER_ROW_REDUCE]
    test rdx, rdx
    jz .iti_no_reduce
    mov rdi, [rbp - ITI_DICT]
    lea rsi, [rel mn___reduce__]
    call dict_add_builtin_func
.iti_no_reduce:
    mov rdx, [rbx + ITER_ROW_SETSTATE]
    test rdx, rdx
    jz .iti_no_setstate
    mov rdi, [rbp - ITI_DICT]
    lea rsi, [rel mn___setstate__]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked
.iti_no_setstate:
    mov rdx, [rbx + ITER_ROW_HINT]
    test rdx, rdx
    jz .iti_no_hint
    mov rdi, [rbp - ITI_DICT]
    lea rsi, [rel mn___length_hint__]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
.iti_no_hint:

    ; The dict goes on the type, and then type_stamp_methods walks it to give
    ; every entry its func_owner -- which is what makes builtin_func_call
    ; refuse a wrong receiver, and what gives these two the slot-wrapper
    ; spelling in a repr.
    mov rax, [rbx + ITER_ROW_TYPE]
    mov rcx, [rbp - ITI_DICT]
    mov [rax + PyTypeObject.tp_dict], rcx
    mov rdi, rax
    call type_stamp_methods

    inc qword [rbp - ITI_IDX]
    jmp .iti_loop

.iti_done:
    lea rbx, [rel sized_iter_types]
.iti_sized:
    mov rax, [rbx]
    mov rdi, [rax + PyTypeObject.tp_dict]
    lea rsi, [rel mn___len__]
    mov rdx, [rbx + 8]
    call dict_add_builtin_func
    mov rdi, [rbx]
    call type_stamp_methods
    add rbx, 16
    cmp qword [rbx], 0
    jne .iti_sized

    lea rax, [rel enumerate_iter_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    extern add_class_getitem
    call add_class_getitem

    ; Expose __new__ on the subclassable builtin iterator types so
    ; super().__new__(cls, *args) reaches tp_new instead of object.__new__.
    extern dict_add_new
    extern enumerate_method_new
    extern zip_method_new
    extern map_method_new
    extern filter_method_new

    lea rax, [rel enumerate_iter_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    lea rsi, [rel enumerate_method_new]
    call dict_add_new

    lea rax, [rel zip_iter_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    lea rsi, [rel zip_method_new]
    call dict_add_new

    lea rax, [rel map_iter_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    lea rsi, [rel map_method_new]
    call dict_add_new

    lea rax, [rel filter_iter_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    lea rsi, [rel filter_method_new]
    call dict_add_new

    pop rbx
    leave
    ret
END_FUNC iter_types_init

section .rodata
ITER_ROW_TYPE     equ 0
ITER_ROW_ITER     equ 8
ITER_ROW_NEXT     equ 16
ITER_ROW_REDUCE   equ 24
ITER_ROW_SETSTATE equ 32
ITER_ROW_HINT     equ 40
ITER_ROW_SIZE     equ 48

;; ITER_ROW type -- __iter__ and __next__ only, for an iterator pickle cannot
;; rebuild.  ITER_ROW_PICKLE adds the three that make one picklable: CPython
;; gives every iterator it can reconstruct a __reduce__, and pickle, copy and
;; deepcopy all go through it.
%macro ITER_ROW 1
    extern %1_type
    extern %1_method_iter
    extern %1_method_next
    dq %1_type, %1_method_iter, %1_method_next, 0, 0, 0
%endmacro

%macro ITER_ROW_PICKLE 4        ; type, __reduce__, __setstate__, __length_hint__
    extern %1_type
    extern %1_method_iter
    extern %1_method_next
    dq %1_type, %1_method_iter, %1_method_next, %2, %3, %4
%endmacro

; Declare the __reduce__, __setstate__ and __length_hint__ implementations
; here rather than inside the macro, since rows without them pass 0 (and
; `extern 0` is not valid NASM).
extern list_iter_reduce
extern tuple_iter_reduce
extern range_iter_reduce
extern range_iter_setstate
extern range_iter_length_hint
extern longrange_iter_reduce
extern longrange_iter_setstate
extern longrange_iter_length_hint
extern str_iter_reduce
extern str_ascii_iter_reduce
extern bytes_iter_reduce
extern bytearray_iter_reduce
extern seqiter_setstate
extern seqiter_length_hint
extern dictiter_length_hint
extern setiter_length_hint
extern dictrev_length_hint
extern setiter_reduce
extern dictiter_reduce
extern dictrev_reduce
extern reversed_length_hint
extern seq_iter_reduce
extern array_iter_reduce
extern array_iter_setstate
extern seq_iter_length_hint
extern reversed_iter_reduce
extern reversed_iter_setstate
extern callable_iter_reduce
extern ga_iter_reduce
extern enumerate_iter_reduce
extern filter_iter_reduce
extern map_iter_reduce
extern zip_iter_reduce
extern zip_iter_setstate

align 8
iter_type_table:
    ITER_ROW_PICKLE list_iter, list_iter_reduce, seqiter_setstate, seqiter_length_hint
    ITER_ROW_PICKLE tuple_iter, tuple_iter_reduce, seqiter_setstate, seqiter_length_hint
    ITER_ROW_PICKLE range_iter, range_iter_reduce, range_iter_setstate, range_iter_length_hint
    ITER_ROW_PICKLE longrange_iter, longrange_iter_reduce, longrange_iter_setstate, longrange_iter_length_hint
    ITER_ROW_PICKLE str_iter, str_iter_reduce, seqiter_setstate, seqiter_length_hint
    ITER_ROW_PICKLE str_ascii_iter, str_ascii_iter_reduce, seqiter_setstate, seqiter_length_hint
    ITER_ROW_PICKLE bytes_iter, bytes_iter_reduce, seqiter_setstate, seqiter_length_hint
    ITER_ROW_PICKLE bytearray_iter, bytearray_iter_reduce, seqiter_setstate, seqiter_length_hint
    ITER_ROW memoryview_iter
    ; Snapshot remaining occupied slots into a list for pickling, matching
    ; CPython's setiter_reduce and dictiter_reduce.
    ITER_ROW_PICKLE set_iter, setiter_reduce, 0, setiter_length_hint
    ITER_ROW_PICKLE dict_iter, dictiter_reduce, 0, dictiter_length_hint
    ITER_ROW_PICKLE dict_value_iter, dictiter_reduce, 0, dictiter_length_hint
    ITER_ROW_PICKLE dict_item_iter, dictiter_reduce, 0, dictiter_length_hint
    ITER_ROW_PICKLE dict_rev_iter, dictrev_reduce, 0, dictrev_length_hint
    ITER_ROW_PICKLE dict_rev_value_iter, dictrev_reduce, 0, dictrev_length_hint
    ITER_ROW_PICKLE dict_rev_item_iter, dictrev_reduce, 0, dictrev_length_hint
    ITER_ROW line_iter
    ITER_ROW ctx_keys_iter
    ITER_ROW ctx_values_iter
    ITER_ROW ctx_items_iter
    ITER_ROW positions_iter
    ITER_ROW_PICKLE enumerate_iter, enumerate_iter_reduce, 0, 0
    ITER_ROW_PICKLE zip_iter, zip_iter_reduce, zip_iter_setstate, 0
    ITER_ROW_PICKLE map_iter, map_iter_reduce, 0, 0
    ITER_ROW_PICKLE filter_iter, filter_iter_reduce, 0, 0
    ITER_ROW_PICKLE callable_iter, callable_iter_reduce, 0, 0
    ITER_ROW_PICKLE seq_iter, seq_iter_reduce, seqiter_setstate, seq_iter_length_hint
    ITER_ROW_PICKLE array_iter, array_iter_reduce, array_iter_setstate, 0
    ITER_ROW_PICKLE reversed_iter, reversed_iter_reduce, reversed_iter_setstate, reversed_length_hint
    ITER_ROW_PICKLE list_rev_iter, reversed_iter_reduce, reversed_iter_setstate, reversed_length_hint
    ITER_ROW_PICKLE ga_iter, ga_iter_reduce, 0, 0
ITER_TYPE_COUNT equ ($ - iter_type_table) / ITER_ROW_SIZE

;; The iterators len() takes, each with its __len__.
extern ctx_keys_iter_method_len
extern ctx_values_iter_method_len
extern ctx_items_iter_method_len
extern mn___len__
sized_iter_types:
    dq ctx_keys_iter_type, ctx_keys_iter_method_len
    dq ctx_values_iter_type, ctx_values_iter_method_len
    dq ctx_items_iter_type, ctx_items_iter_method_len
    dq 0
