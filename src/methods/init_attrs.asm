; init_attrs.asm - publishing the attributes a tp_getattr already answers.
;
; dir() sees a type's tp_dict over the MRO plus the instance dict, so an
; attribute answered only by tp_getattr does not appear in dir() and cannot be
; reached through the type object (which inspect.getmembers, pydoc,
; unittest.mock autospec, and types.py rely on, e.g. `type(FunctionType.__code__)`).
;
; dict_add_getattr builds a read-only getset descriptor whose getter IS the
; type's tp_getattr with GS_NAMED stamped, so the descriptor carries its
; registered name and one getter serves every attribute it knows (as
; methods/init.asm does for memoryview).  This file drives that registration
; from a table for types with many getattr-backed attributes.
;
; ONLY a name the row's getattr actually answers may be listed: a getset whose
; getter returns NULL for its own name raises where the caller expected a miss
; (for example, builtin_func_getattr does not handle `__doc__`).
;
; This publishes existing instance attributes on their type objects rather than
; implementing them.  (Unbound builtin_function_or_method.__self__ returns its
; module in builtins.asm.)

%include "macros.inc"
%include "object.inc"

extern add_new_staticmethod
extern dict_new
extern dict_add_getattr
extern dict_add_builtin_func
extern type_stamp_methods
extern dict_view_reversed
extern dict_keys_view_type
extern dict_values_view_type
extern dict_items_view_type
extern ellipsis_type
extern notimpl_type
extern ellipsis_reduce
extern notimpl_reduce

section .text

;; ============================================================================
;; attr_types_init() -> nothing; five types gain the names their getattr knows
;;
;; Called from methods_init, after the types it names are in place.  A type
;; that already HAS a tp_dict is added to rather than replaced -- func_type and
;; the exception base both have one, and building a second would drop
;; everything already in it.
;; ============================================================================
ATI_IDX   equ 8
ATI_DICT  equ 16
ATI_ROW   equ 24
ATI_NAME  equ 32
ATI_FRAME equ 40            ; + 1 push = 48, 16-aligned

global attr_types_init
DEF_FUNC attr_types_init, ATI_FRAME
    push rbx

    ; The three dict views get __reversed__ here rather than in a table of
    ; their own: `reversed(d.keys())` was "'dict_keys' object is not
    ; reversible", though the dict itself has had one all along and the
    ; reverse iterator already carries the kind that tells the three apart.
    call dict_view_add_reversed
    call sre_add_class_getitem
    call singleton_add_reduce
    call buffer_add_method_buffer

    mov qword [rbp - ATI_IDX], 0

.ati_type_loop:
    mov rax, [rbp - ATI_IDX]
    cmp rax, ATTR_TYPE_COUNT
    jge .ati_done

    imul rax, rax, ATTR_ROW_SIZE
    lea rbx, [rel attr_type_table]
    add rbx, rax
    mov [rbp - ATI_ROW], rbx

    ; The type's dict, made where there is none.
    mov rax, [rbx + ATTR_ROW_TYPE]
    mov rax, [rax + PyTypeObject.tp_dict]
    test rax, rax
    jnz .ati_have_dict
    call dict_new
    mov rbx, [rbp - ATI_ROW]
    mov rcx, [rbx + ATTR_ROW_TYPE]
    mov [rcx + PyTypeObject.tp_dict], rax
.ati_have_dict:
    mov [rbp - ATI_DICT], rax

    ; Each name in the row's list, through the row's own tp_getattr.
    mov qword [rbp - ATI_NAME], 0
.ati_name_loop:
    mov rbx, [rbp - ATI_ROW]
    mov rcx, [rbp - ATI_NAME]
    cmp rcx, [rbx + ATTR_ROW_COUNT]
    jge .ati_names_done
    mov rax, [rbx + ATTR_ROW_NAMES]
    mov rsi, [rax + rcx*8]
    mov rdi, [rbp - ATI_DICT]
    mov rdx, [rbx + ATTR_ROW_GETATTR]
    call dict_add_getattr
    inc qword [rbp - ATI_NAME]
    jmp .ati_name_loop

.ati_names_done:
    ; type_stamp_methods walks the dict and gives every entry its func_owner.
    ; A getset descriptor is not a builtin function and is left alone, which is
    ; why methods/init.asm can call it after memoryview's twelve.
    mov rbx, [rbp - ATI_ROW]
    mov rdi, [rbx + ATTR_ROW_TYPE]
    call type_stamp_methods

    inc qword [rbp - ATI_IDX]
    jmp .ati_type_loop

.ati_done:
    ; Register code.replace as a callable method descriptor on code_type so
    ; both co.replace(...) and types.CodeType.replace(co, ...) work.
    extern code_method_replace
    extern add_method_to_dict_checked_kw
    lea rax, [rel code_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    lea rsi, [rel an_co_replace]
    lea rdx, [rel code_method_replace]
    mov ecx, 1
    mov r8d, -1
    call add_method_to_dict_checked_kw
    lea rdi, [rel code_type]
    call type_stamp_methods

    ; traceback.__dir__ returns only the 4 tb_* attributes (matching CPython).
    extern traceback_type
    extern traceback_method_dir
    lea rbx, [rel traceback_type]
    mov rdi, [rbx + PyTypeObject.tp_dict]
    CSTRING rsi, "__dir__"
    lea rdx, [rel traceback_method_dir]
    call dict_add_builtin_func
    mov rdi, rbx
    call type_stamp_methods

    ; Stamp non-zero tp_version on finalized static builtin types so both
    ; type_lookup_cached and LOAD_ATTR_METHOD_NO_DICT hit on dict/list/str/etc.
    lea rbx, [rel static_versioned_types]
.ati_ver_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .ati_ver_done
    extern type_bump_version
    call type_bump_version
    add rbx, 8
    jmp .ati_ver_loop
.ati_ver_done:
    pop rbx
    leave
    ret
END_FUNC attr_types_init


;; ============================================================================
;; singleton_add_reduce() -> nothing; Ellipsis and NotImplemented gain
;; __reduce__
;;
;; Gives Ellipsis and NotImplemented tp_dicts with __reduce__, returning their
;; builtin global names so pickle can round-trip the two singletons instead of
;; inheriting object.__reduce__.
;; ============================================================================
SAR_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL singleton_add_reduce, SAR_FRAME
    push rbx
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel an_reduce]
    lea rdx, [rel ellipsis_reduce]
    call dict_add_builtin_func
    ; EllipsisType keeps its constructor in tp_new; without an entry here
    ; `EllipsisType.__new__` resolved to object.__new__ and was refused.
    extern ellipsis_method_new
    mov rdi, rbx
    lea rsi, [rel ellipsis_method_new]
    call add_new_staticmethod
    lea rax, [rel ellipsis_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel an_reduce]
    lea rdx, [rel notimpl_reduce]
    call dict_add_builtin_func
    ; NotImplementedType keeps its constructor in tp_new; without an entry here
    ; `NotImplementedType.__new__` resolved to object.__new__ and was refused.
    extern notimpl_method_new
    mov rdi, rbx
    lea rsi, [rel notimpl_method_new]
    call add_new_staticmethod
    lea rax, [rel notimpl_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; NoneType has no tp_dict either, and its nb_bool could not be reached by
    ; name.  __reduce__ is not among these: None pickles as a type code, not
    ; through the reduction protocol.
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel an_bool]
    extern none_method_bool
    lea rdx, [rel none_method_bool]
    call dict_add_builtin_func
    extern none_type
    ; NoneType keeps its constructor in tp_new; without an entry here
    ; `NoneType.__new__` resolved to object.__new__ and was refused.
    extern none_method_new
    mov rdi, rbx
    lea rsi, [rel none_method_new]
    call add_new_staticmethod
    ; NoneType.__doc__ is None (do not inherit object.__doc__).
    CSTRING rdi, "__doc__"
    extern str_intern_cstr
    call str_intern_cstr
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    LOAD_NONE rdx
    extern dict_set_str
    call dict_set_str
    add rsp, 8
    pop rdi
    extern obj_decref
    call obj_decref
    lea rax, [rel none_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC singleton_add_reduce

;; ============================================================================
;; dict_view_add_reversed() -> nothing; the three views gain __reversed__
;;
;; Their tp_dicts are made by repr_types_init, which runs first, so there is
;; one to add into.
;; ============================================================================
DVA_IDX   equ 8
DVA_DICT  equ 16
DVA_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dict_view_add_reversed, DVA_FRAME
    push rbx
    mov qword [rbp - DVA_IDX], 0
.dva_loop:
    mov rax, [rbp - DVA_IDX]
    cmp rax, 3
    jge .dva_done
    lea rcx, [rel dict_view_types]
    mov rbx, [rcx + rax*8]
    mov rax, [rbx + PyTypeObject.tp_dict]
    test rax, rax
    jnz .dva_have
    call dict_new
    mov [rbx + PyTypeObject.tp_dict], rax
.dva_have:
    mov rdi, rax
    mov [rbp - DVA_DICT], rax
    lea rsi, [rel an_reversed]
    lea rdx, [rel dict_view_reversed]
    call dict_add_builtin_func
    ; .mapping is on all three; .isdisjoint only on the two that are set-like,
    ; which is the order dict_view_types is in.
    mov rdi, [rbp - DVA_DICT]
    lea rsi, [rel an_mapping]
    extern dict_view_get_mapping
    lea rdx, [rel dict_view_get_mapping]
    xor ecx, ecx
    extern dict_add_getset
    call dict_add_getset
    mov rdi, [rbp - DVA_DICT]
    lea rsi, [rel an_iter]
    lea rcx, [rel dict_view_iter_fns]
    mov rax, [rbp - DVA_IDX]
    mov rdx, [rcx + rax*8]
    call dict_add_builtin_func
    mov rdi, [rbp - DVA_DICT]
    lea rsi, [rel an_len]
    lea rcx, [rel dict_view_len_fns]
    mov rax, [rbp - DVA_IDX]
    mov rdx, [rcx + rax*8]
    call dict_add_builtin_func
    mov rdi, [rbp - DVA_DICT]
    cmp qword [rbp - DVA_IDX], 1
    je .dva_stamp
    lea rsi, [rel an_contains]
    extern generic_method_contains
    lea rdx, [rel generic_method_contains]
    call dict_add_builtin_func
    mov rdi, [rbp - DVA_DICT]
    lea rsi, [rel an_isdisjoint]
    extern dict_view_isdisjoint
    lea rdx, [rel dict_view_isdisjoint]
    call dict_add_builtin_func
.dva_stamp:
    mov rdi, rbx
    call type_stamp_methods
    inc qword [rbp - DVA_IDX]
    jmp .dva_loop
.dva_done:
    pop rbx
    leave
    ret
END_FUNC dict_view_add_reversed

;; ============================================================================
;; sre_add_class_getitem() -> nothing; re.Match and re.Pattern become
;; subscriptable
;;
;; PEP 585 on the two regex types: `re.Match[str]` and `re.Pattern[bytes]` are
;; what a typed stdlib writes, and `test_clinic` reads `re.Match[str]` at
;; module scope -- so its absence aborted the whole file.  Neither type has a
;; tp_dict of its own, so one is made here; nothing else needs one.
;; ============================================================================
SCG_IDX   equ 8
SCG_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sre_add_class_getitem, SCG_FRAME
    push rbx
    mov qword [rbp - SCG_IDX], 0
.scg_loop:
    mov rax, [rbp - SCG_IDX]
    cmp rax, 2
    jge .scg_done
    lea rcx, [rel sre_subscriptable_types]
    mov rbx, [rcx + rax*8]
    mov rax, [rbx + PyTypeObject.tp_dict]
    test rax, rax
    jnz .scg_have
    call dict_new
    mov [rbx + PyTypeObject.tp_dict], rax
.scg_have:
    mov rdi, rax
    extern add_class_getitem
    call add_class_getitem
    mov rdi, rbx
    call type_stamp_methods
    inc qword [rbp - SCG_IDX]
    jmp .scg_loop
.scg_done:
    pop rbx
    leave
    ret
END_FUNC sre_add_class_getitem

;; ============================================================================
;; buffer_add_method_buffer() -> nothing
;; Install __buffer__ on bytes/bytearray/memoryview and __release_buffer__ on
;; bytearray/memoryview (matching CPython's PyBufferProcs slot wrappers).
;; ============================================================================
BAB_IDX   equ 8
BAB_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL buffer_add_method_buffer, BAB_FRAME
    push rbx
    mov qword [rbp - BAB_IDX], 0
.bab_loop:
    mov rax, [rbp - BAB_IDX]
    cmp rax, 3
    jge .bab_done
    lea rcx, [rel buffer_types_list]
    mov rbx, [rcx + rax*8]
    mov rdi, [rbx + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .bab_next
    lea rsi, [rel an_buffer]
    lea rcx, [rel buffer_dunder_fns]
    mov rdx, [rcx + rax*8]
    call dict_add_builtin_func
    mov rax, [rbp - BAB_IDX]
    lea rcx, [rel buffer_rel_fns]
    mov rdx, [rcx + rax*8]
    test rdx, rdx
    jz .bab_stamp
    mov rdi, [rbx + PyTypeObject.tp_dict]
    lea rsi, [rel an_release_buffer]
    call dict_add_builtin_func
.bab_stamp:
    mov rdi, rbx
    call type_stamp_methods
.bab_next:
    inc qword [rbp - BAB_IDX]
    jmp .bab_loop
.bab_done:
    pop rbx
    leave
    ret
END_FUNC buffer_add_method_buffer

section .rodata
an_reversed:       db "__reversed__", 0
an_iter:           db "__iter__", 0
an_len:            db "__len__", 0
an_contains:       db "__contains__", 0
an_mapping:        db "mapping", 0
an_isdisjoint:     db "isdisjoint", 0
an_reduce:         db "__reduce__", 0
an_bool:           db "__bool__", 0
an_buffer:         db "__buffer__", 0
an_release_buffer: db "__release_buffer__", 0

align 8
extern bytes_type
extern bytearray_type
extern memoryview_type
extern bytes_method_buffer
extern bytearray_method_buffer
extern memoryview_method_buffer
extern wrap_releasebuffer
buffer_types_list:
    dq bytes_type, bytearray_type, memoryview_type
buffer_dunder_fns:
    dq bytes_method_buffer, bytearray_method_buffer, memoryview_method_buffer
buffer_rel_fns:
    dq 0, wrap_releasebuffer, wrap_releasebuffer

align 8
dict_view_types:
    dq dict_keys_view_type, dict_values_view_type, dict_items_view_type
extern dict_keys_view_method_iter
extern dict_values_view_method_iter
extern dict_items_view_method_iter
extern dict_keys_view_method_len
extern dict_values_view_method_len
extern dict_items_view_method_len
dict_view_iter_fns:
    dq dict_keys_view_method_iter, dict_values_view_method_iter, dict_items_view_method_iter
dict_view_len_fns:
    dq dict_keys_view_method_len, dict_values_view_method_len, dict_items_view_method_len

align 8
extern sre_match_type
extern sre_pattern_type
sre_subscriptable_types:
    dq sre_match_type, sre_pattern_type

; --- exceptions: what exc_getattr answers -----------------------------------
; sorted(dir(ValueError(1))) was short of every one of these, so
; inspect.getmembers(e) came back with 26 entries against CPython's 33.
an_args:              db "args", 0
an_traceback:         db "__traceback__", 0
an_cause:             db "__cause__", 0
an_context:           db "__context__", 0
an_suppress:          db "__suppress_context__", 0

align 8
; __notes__ is deliberately absent: PEP 678 creates it on the first add_note()
; and CPython's dir() does not list it before then either.
exc_attr_names:
    dq an_args, an_traceback, an_cause, an_context, an_suppress, an_f_dict
EXC_ATTR_COUNT equ ($ - exc_attr_names) / 8

; --- functions: what func_getattr answers -----------------------------------
; __code__ and __globals__ are deliberately NOT here: methods/init.asm gives
; those two hand-made descriptors, because types.py takes
; GetSetDescriptorType and MemberDescriptorType from their types and each has
; to be a particular kind.
an_f_name:      db "__name__", 0
an_f_qualname:  db "__qualname__", 0
an_f_defaults:  db "__defaults__", 0
an_f_kwdefaults: db "__kwdefaults__", 0
an_f_closure:   db "__closure__", 0
an_f_annotations: db "__annotations__", 0
an_f_module:    db "__module__", 0
an_f_doc:       db "__doc__", 0
an_f_dict:      db "__dict__", 0
an_f_builtins:  db "__builtins__", 0
an_f_tparams:   db "__type_params__", 0

align 8
func_attr_names:
    dq an_f_name, an_f_qualname, an_f_defaults, an_f_kwdefaults, an_f_closure
    dq an_f_annotations, an_f_module, an_f_doc, an_f_dict
    dq an_f_builtins, an_f_tparams
FUNC_ATTR_COUNT equ ($ - func_attr_names) / 8

; --- frames: what frameobj_getattr answers ----------------------------------
an_fr_back:     db "f_back", 0
an_fr_code:     db "f_code", 0
an_fr_globals:  db "f_globals", 0
an_fr_builtins: db "f_builtins", 0
an_fr_locals:   db "f_locals", 0
an_fr_lineno:   db "f_lineno", 0
an_fr_lasti:    db "f_lasti", 0
an_fr_trace:    db "f_trace", 0
an_fr_tlines:   db "f_trace_lines", 0
an_fr_topcodes: db "f_trace_opcodes", 0

align 8
frame_attr_names:
    dq an_fr_back, an_fr_code, an_fr_globals, an_fr_builtins, an_fr_locals
    dq an_fr_lineno, an_fr_lasti, an_fr_trace, an_fr_tlines, an_fr_topcodes
FRAME_ATTR_COUNT equ ($ - frame_attr_names) / 8

; --- code objects: what code_getattr answers --------------------------------
; code_type had NO tp_dict at all, so dir(f.__code__) listed object's dunders
; and nothing else -- and dis.py reads co_* off the type in places.
an_co_name:     db "co_name", 0
an_co_qualname: db "co_qualname", 0
an_co_filename: db "co_filename", 0
an_co_consts:   db "co_consts", 0
an_co_names:    db "co_names", 0
an_co_lpnames:  db "co_localsplusnames", 0
an_co_varnames: db "co_varnames", 0
an_co_cellvars: db "co_cellvars", 0
an_co_freevars: db "co_freevars", 0
an_co_firstln:  db "co_firstlineno", 0
an_co_flags:    db "co_flags", 0
an_co_nlocals:  db "co_nlocals", 0
an_co_stacksize: db "co_stacksize", 0
an_co_argcount: db "co_argcount", 0
an_co_posonly:  db "co_posonlyargcount", 0
an_co_kwonly:   db "co_kwonlyargcount", 0
an_co_linetable: db "co_linetable", 0
an_co_exctable: db "co_exceptiontable", 0
an_co_code:     db "co_code", 0
an_co_lines:    db "co_lines", 0
an_co_positions: db "co_positions", 0
an_co_lnotab:   db "co_lnotab", 0
an_co_replace:  db "replace", 0

align 8
code_attr_names:
    dq an_co_name, an_co_qualname, an_co_filename, an_co_consts, an_co_names
    dq an_co_lpnames, an_co_varnames, an_co_cellvars, an_co_freevars
    dq an_co_firstln, an_co_flags, an_co_nlocals, an_co_stacksize
    dq an_co_argcount, an_co_posonly, an_co_kwonly, an_co_linetable
    dq an_co_exctable, an_co_code, an_co_lines, an_co_positions, an_co_lnotab
CODE_ATTR_COUNT equ ($ - code_attr_names) / 8

; --- builtin functions & descriptors ----------------------------------------
an_b_name:      db "__name__", 0
an_b_qualname:  db "__qualname__", 0
an_b_module:    db "__module__", 0
an_b_self:      db "__self__", 0
an_b_objclass:  db "__objclass__", 0
an_b_doc:       db "__doc__", 0
an_b_textsig:   db "__text_signature__", 0

align 8
builtin_attr_names:
    dq an_b_name, an_b_qualname, an_b_module, an_b_self, an_b_doc, an_b_textsig
BUILTIN_ATTR_COUNT equ ($ - builtin_attr_names) / 8

align 8
descr_attr_names:
    dq an_b_name, an_b_qualname, an_b_objclass, an_b_doc, an_b_textsig
DESCR_ATTR_COUNT equ ($ - descr_attr_names) / 8

align 8
mw_attr_names:
    dq an_b_name, an_b_qualname, an_b_self, an_b_objclass, an_b_doc, an_b_textsig
MW_ATTR_COUNT equ ($ - mw_attr_names) / 8

; --- slot-only attributes published on builtin types for dir()/hasattr() ----
an_m_func:      db "__func__", 0
an_m_wrapped:   db "__wrapped__", 0
align 8
method_attr_names:
    dq an_m_func, an_b_self, an_b_name, an_b_qualname, an_b_doc, an_b_module
METHOD_ATTR_COUNT equ ($ - method_attr_names) / 8

an_tb_frame:    db "tb_frame", 0
an_tb_lasti:    db "tb_lasti", 0
an_tb_lineno:   db "tb_lineno", 0
an_tb_next:     db "tb_next", 0
align 8
tb_attr_names:
    dq an_tb_frame, an_tb_lasti, an_tb_lineno, an_tb_next
TB_ATTR_COUNT equ ($ - tb_attr_names) / 8

an_sm_group:    db "group", 0
an_sm_groups:   db "groups", 0
an_sm_gdict:    db "groupdict", 0
an_sm_start:    db "start", 0
an_sm_end:      db "end", 0
an_sm_span:     db "span", 0
an_sm_expand:   db "expand", 0
an_sm_pos:      db "pos", 0
an_sm_endpos:   db "endpos", 0
an_sm_lastidx:  db "lastindex", 0
an_sm_lastgrp:  db "lastgroup", 0
an_sm_re:       db "re", 0
an_sm_string:   db "string", 0
an_sm_regs:     db "regs", 0
align 8
sre_match_attr_names:
    dq an_sm_group, an_sm_groups, an_sm_gdict, an_sm_start, an_sm_end
    dq an_sm_span, an_sm_expand, an_sm_pos, an_sm_endpos, an_sm_lastidx
    dq an_sm_lastgrp, an_sm_re, an_sm_string, an_sm_regs
SRE_MATCH_ATTR_COUNT equ ($ - sre_match_attr_names) / 8

an_sp_search:   db "search", 0
an_sp_match:    db "match", 0
an_sp_fullm:    db "fullmatch", 0
an_sp_split:    db "split", 0
an_sp_findall:  db "findall", 0
an_sp_finditer: db "finditer", 0
an_sp_sub:      db "sub", 0
an_sp_subn:     db "subn", 0
an_sp_flags:    db "flags", 0
an_sp_gindex:   db "groupindex", 0
an_sp_pattern:  db "pattern", 0
an_sp_scanner:  db "scanner", 0
align 8
sre_pat_attr_names:
    dq an_sp_search, an_sp_match, an_sp_fullm, an_sp_split, an_sp_findall
    dq an_sp_finditer, an_sp_sub, an_sp_subn, an_sp_flags, an_sm_groups
    dq an_sp_gindex, an_sp_pattern, an_sp_scanner
SRE_PAT_ATTR_COUNT equ ($ - sre_pat_attr_names) / 8

an_se_msg:      db "msg", 0
an_se_filename: db "filename", 0
an_se_lineno:   db "lineno", 0
an_se_offset:   db "offset", 0
an_se_text:     db "text", 0
an_se_endln:    db "end_lineno", 0
an_se_endoff:   db "end_offset", 0
an_se_pfl:      db "print_file_and_line", 0
align 8
syntaxerr_attr_names:
    dq an_se_msg, an_se_filename, an_se_lineno, an_se_offset, an_se_text
    dq an_se_endln, an_se_endoff, an_se_pfl
SYNTAXERR_ATTR_COUNT equ ($ - syntaxerr_attr_names) / 8

an_eg_message:  db "message", 0
an_eg_excs:     db "exceptions", 0
align 8
eg_attr_names:
    dq an_eg_message, an_eg_excs
EG_ATTR_COUNT equ ($ - eg_attr_names) / 8

an_ie_name:     db "name", 0
an_ie_path:     db "path", 0
an_ie_nfrom:    db "name_from", 0
align 8
importerr_attr_names:
    dq an_ie_name, an_ie_path, an_ie_nfrom
IMPORTERR_ATTR_COUNT equ ($ - importerr_attr_names) / 8

an_si_value:    db "value", 0
align 8
stopiter_attr_names:
    dq an_si_value
STOPITER_ATTR_COUNT equ ($ - stopiter_attr_names) / 8

an_ae_obj:      db "obj", 0
align 8
attrerr_attr_names:
    dq an_ie_name, an_ae_obj
ATTRERR_ATTR_COUNT equ ($ - attrerr_attr_names) / 8

align 8
nameerr_attr_names:
    dq an_ie_name
NAMEERR_ATTR_COUNT equ ($ - nameerr_attr_names) / 8

an_sl_start:    db "start", 0
an_sl_stop:     db "stop", 0
an_sl_step:     db "step", 0
align 8
slice_attr_names:
    dq an_sl_start, an_sl_stop, an_sl_step
SLICE_ATTR_COUNT equ ($ - slice_attr_names) / 8

an_pr_fget:     db "fget", 0
an_pr_fset:     db "fset", 0
an_pr_fdel:     db "fdel", 0
align 8
prop_attr_names:
    dq an_pr_fget, an_pr_fset, an_pr_fdel, an_b_doc
PROP_ATTR_COUNT equ ($ - prop_attr_names) / 8

align 8
cm_sm_attr_names:
    dq an_m_func, an_m_wrapped
CM_SM_ATTR_COUNT equ ($ - cm_sm_attr_names) / 8

an_cx_real:     db "real", 0
an_cx_imag:     db "imag", 0
align 8
complex_attr_names:
    dq an_cx_real, an_cx_imag
COMPLEX_ATTR_COUNT equ ($ - complex_attr_names) / 8

an_su_this:     db "__thisclass__", 0
an_su_scls:     db "__self_class__", 0
align 8
super_attr_names:
    dq an_su_this, an_b_self, an_su_scls
SUPER_ATTR_COUNT equ ($ - super_attr_names) / 8

an_cl_cont:     db "cell_contents", 0
align 8
cell_attr_names:
    dq an_cl_cont
CELL_ATTR_COUNT equ ($ - cell_attr_names) / 8

; --- GenericAlias and UnionType attributes ---
an_ga_origin:     db "__origin__", 0
an_ga_args:       db "__args__", 0
an_ga_params:     db "__parameters__", 0
an_ga_unpacked:   db "__unpacked__", 0
an_ga_tup_args:   db "__typing_unpacked_tuple_args__", 0

align 8
ga_attr_names:
    dq an_ga_origin, an_ga_args, an_ga_params, an_ga_unpacked, an_ga_tup_args
GA_ATTR_COUNT equ ($ - ga_attr_names) / 8

align 8
union_attr_names:
    dq an_ga_args, an_ga_params
UNION_ATTR_COUNT equ ($ - union_attr_names) / 8

ATTR_ROW_TYPE    equ 0
ATTR_ROW_GETATTR equ 8
ATTR_ROW_NAMES   equ 16
ATTR_ROW_COUNT   equ 24
ATTR_ROW_SIZE    equ 32

%macro ATTR_ROW 4               ; type, getattr fn, names label, count
    extern %1
    extern %2
    dq %1, %2, %3, %4
%endmacro

align 8
attr_type_table:
    ATTR_ROW exc_BaseException_type, exc_getattr,         exc_attr_names,     EXC_ATTR_COUNT
    ATTR_ROW func_type,              func_getattr,        func_attr_names,    FUNC_ATTR_COUNT
    ATTR_ROW frame_object_type,      frameobj_getattr,    frame_attr_names,   FRAME_ATTR_COUNT
    ATTR_ROW code_type,              code_getattr,        code_attr_names,    CODE_ATTR_COUNT
    extern method_descriptor_type
    extern wrapper_descriptor_type
    extern method_wrapper_type
    ATTR_ROW builtin_func_type,      builtin_func_getattr,   builtin_attr_names, BUILTIN_ATTR_COUNT
    ATTR_ROW method_descriptor_type, builtin_func_getattr,   descr_attr_names,   DESCR_ATTR_COUNT
    ATTR_ROW wrapper_descriptor_type, builtin_func_getattr,  descr_attr_names,   DESCR_ATTR_COUNT
    ATTR_ROW method_wrapper_type,    method_wrapper_getattr, mw_attr_names,      MW_ATTR_COUNT
    ATTR_ROW generic_alias_type,     generic_alias_getattr,  ga_attr_names,      GA_ATTR_COUNT
    ATTR_ROW union_type,             union_getattr,          union_attr_names,   UNION_ATTR_COUNT
    ATTR_ROW method_type,            method_getattr,         method_attr_names,  METHOD_ATTR_COUNT
    ATTR_ROW traceback_type,         traceback_getattr,      tb_attr_names,      TB_ATTR_COUNT
    ATTR_ROW sre_match_type,         sre_match_getattr,      sre_match_attr_names, SRE_MATCH_ATTR_COUNT
    ATTR_ROW sre_pattern_type,       sre_pattern_getattr,    sre_pat_attr_names, SRE_PAT_ATTR_COUNT
    ATTR_ROW exc_SyntaxError_type,   exc_getattr,            syntaxerr_attr_names, SYNTAXERR_ATTR_COUNT
    ATTR_ROW exc_BaseExceptionGroup_type, eg_getattr,        eg_attr_names,      EG_ATTR_COUNT
    ATTR_ROW exc_ImportError_type,   exc_getattr,            importerr_attr_names, IMPORTERR_ATTR_COUNT
    ATTR_ROW exc_StopIteration_type, exc_getattr,            stopiter_attr_names, STOPITER_ATTR_COUNT
    ATTR_ROW exc_AttributeError_type, exc_getattr,           attrerr_attr_names, ATTRERR_ATTR_COUNT
    ATTR_ROW exc_NameError_type,     exc_getattr,            nameerr_attr_names, NAMEERR_ATTR_COUNT
    ATTR_ROW slice_type,             slice_getattr,          slice_attr_names,   SLICE_ATTR_COUNT
    ATTR_ROW property_type,          property_getattr,       prop_attr_names,    PROP_ATTR_COUNT
    extern classmethod_descriptor_type
    extern classmethod_descr_getattr
    ATTR_ROW classmethod_type,       descr_func_attr,        cm_sm_attr_names,   CM_SM_ATTR_COUNT
    ATTR_ROW classmethod_descriptor_type, classmethod_descr_getattr, descr_attr_names, DESCR_ATTR_COUNT
    ATTR_ROW staticmethod_type,      descr_func_attr,        cm_sm_attr_names,   CM_SM_ATTR_COUNT
    ATTR_ROW super_type,             super_getattr_value,    super_attr_names,   SUPER_ATTR_COUNT
    ATTR_ROW cell_type,              cell_getattr,           cell_attr_names,    CELL_ATTR_COUNT
ATTR_TYPE_COUNT equ ($ - attr_type_table) / ATTR_ROW_SIZE

; Static builtin types whose tp_dicts are finalized by methods_init and never
; mutated thereafter.  Stamped with unique non-zero tp_versions at startup end.
%macro VER_TYPE 1
    extern %1
    dq %1
%endmacro

align 8
static_versioned_types:
    VER_TYPE object_type
    VER_TYPE type_type
    VER_TYPE int_type
    VER_TYPE bool_type
    VER_TYPE float_type
    VER_TYPE complex_type
    VER_TYPE str_type
    VER_TYPE bytes_type
    VER_TYPE bytearray_type
    VER_TYPE list_type
    VER_TYPE tuple_type
    VER_TYPE dict_type
    VER_TYPE set_type
    VER_TYPE frozenset_type
    VER_TYPE slice_type
    VER_TYPE range_obj_type
    VER_TYPE memoryview_type
    VER_TYPE func_type
    VER_TYPE builtin_func_type
    VER_TYPE method_type
    VER_TYPE method_descriptor_type
    VER_TYPE wrapper_descriptor_type
    VER_TYPE method_wrapper_type
    VER_TYPE code_type
    VER_TYPE module_type
    VER_TYPE dict_keys_view_type
    VER_TYPE dict_values_view_type
    VER_TYPE dict_items_view_type
    VER_TYPE none_type
    VER_TYPE ellipsis_type
    VER_TYPE notimpl_type
    VER_TYPE gen_type
    VER_TYPE coro_type
    VER_TYPE async_gen_type
    VER_TYPE super_type
    VER_TYPE property_type
    VER_TYPE classmethod_type
    VER_TYPE classmethod_descriptor_type
    VER_TYPE staticmethod_type
    VER_TYPE frame_object_type
    VER_TYPE cell_type
    VER_TYPE traceback_type
    VER_TYPE sre_match_type
    VER_TYPE sre_pattern_type
    dq 0
