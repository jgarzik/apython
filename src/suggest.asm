;; ============================================================================
;; suggest.asm -- "Did you mean" for the exception report (Python/suggestions.c)
;;
;; The default excepthook appends a suggestion to the message line of an
;; exception of EXACTLY AttributeError, NameError or ImportError -- a subclass
;; gets none (_Py_Offer_Suggestions checks Py_IS_TYPE):
;;
;;   AttributeError  the closest name in dir(obj)
;;   NameError       the closest of the innermost frame's local variable names
;;                   -- or "self.name" when the frame has a self that has the
;;                   attribute -- then its globals, then its builtins; and for
;;                   a name in sys.stdlib_module_names, "Did you forget to
;;                   import 'name'?"
;;   ImportError     for `from mod import name`, the closest name in dir(mod)
;;
;; "Closest" is CPython's Levenshtein distance over the UTF-8 bytes: a move
;; costs 2 and a case flip 1, nothing further than a third of the two lengths
;; counts, a tie keeps the first found, a list of 750 candidates or more is
;; not searched, and two names whose differing middle is longer than 40 bytes
;; never match.
;;
;; A suggestion is decoration on a report already being written.  Whatever
;; fails while one is worked out -- a __dir__ that raises, a non-str key in a
;; frame's globals -- means there is none, and the error is dropped.
;; ============================================================================

%include "object.inc"
%include "macros.inc"
%include "value.inc"

extern ap_free
extern ap_malloc
extern ap_memcpy
extern ap_strcmp
extern builtin_dir
extern dict_get
extern dict_type
extern exc_AttributeError_type
extern exc_ImportError_type
extern exc_NameError_type
extern list_type
extern none_singleton
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_repr
extern stdlib_module_names_table
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern sys_modules_dict
extern tb_drop_pending
extern tb_write_cstr
extern tb_write_str
extern traceback_type
extern tuple_type
extern type_is_subtype

SG_MAX_ITEMS equ 750        ; MAX_CANDIDATE_ITEMS
SG_MAX_STR   equ 40         ; MAX_STRING_SIZE
SG_MOVE      equ 2          ; MOVE_COST; CASE_COST is 1

section .text

;; ============================================================================
;; tb_write_suggestion(rdi = the exception) -> nothing
;;
;; print_exception_suggestions: the trailer for this exception, if it has
;; one, written straight after its message.  Leaves nothing pending.
;; ============================================================================
TWS_EXC   equ 8
TWS_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC tb_write_suggestion, TWS_FRAME
    mov [rbp - TWS_EXC], rdi
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel exc_AttributeError_type]
    cmp rax, rcx
    je .tws_attr
    lea rcx, [rel exc_NameError_type]
    cmp rax, rcx
    je .tws_name
    lea rcx, [rel exc_ImportError_type]
    cmp rax, rcx
    jne .tws_out
    call sg_import
    jmp .tws_mean
.tws_attr:
    call sg_attribute
.tws_mean:
    test rax, rax
    jz .tws_drop
    mov rdi, rax
    call sg_write_mean
    jmp .tws_drop
.tws_name:
    call sg_name
.tws_drop:
    call tb_drop_pending
.tws_out:
    leave
    ret
END_FUNC tb_write_suggestion

;; ============================================================================
;; sg_write_mean(rdi = the suggestion, a str, owned) -> nothing
;;
;; ". Did you mean: 'x'?" -- the suggestion by repr, as %R formats it.  A repr
;; that fails writes nothing.  The suggestion is released.
;; ============================================================================
SWM_SUG   equ 8
SWM_REPR  equ 16
SWM_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sg_write_mean, SWM_FRAME
    mov [rbp - SWM_SUG], rdi
    call obj_repr               ; err: 0 writes no suggestion
    mov [rbp - SWM_REPR], rax
    mov rdi, [rbp - SWM_SUG]
    call obj_decref
    cmp qword [rbp - SWM_REPR], 0
    je .swm_out
    CSTRING rdi, ". Did you mean: "
    call tb_write_cstr
    mov rdi, [rbp - SWM_REPR]
    call tb_write_str
    CSTRING rdi, "?"
    call tb_write_cstr
    mov rdi, [rbp - SWM_REPR]
    call obj_decref
.swm_out:
    leave
    ret
END_FUNC sg_write_mean

;; ============================================================================
;; sg_attribute(rdi = an AttributeError) -> rax = the suggestion, an owned
;;   str, or 0
;;
;; get_suggestions_for_attribute_error: .name must be an exact str and .obj
;; set; then the closest name in dir(obj).  An .obj of None is taken as
;; unset, which is what it reads as here when nothing set it (CPython's NULL).
;; ============================================================================
SAT_EXC   equ 8
SAT_NAME  equ 16            ; owned
SAT_OBJ   equ 24            ; owned; also dir()'s one-argument vector
SAT_DIR   equ 32            ; owned
SAT_RES   equ 40
SAT_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sg_attribute, SAT_FRAME
    mov [rbp - SAT_EXC], rdi
    xor eax, eax
    mov [rbp - SAT_NAME], rax
    mov [rbp - SAT_OBJ], rax
    mov [rbp - SAT_DIR], rax
    mov [rbp - SAT_RES], rax
    CSTRING rsi, "name"
    call sg_field
    mov [rbp - SAT_NAME], rax
    mov rdi, rax
    call sg_is_str
    test eax, eax
    jz .sat_out
    mov rdi, [rbp - SAT_EXC]
    CSTRING rsi, "obj"
    call sg_field
    mov [rbp - SAT_OBJ], rax
    test rax, rax
    jz .sat_out
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .sat_out
    lea rdi, [rbp - SAT_OBJ]
    mov esi, 1
    call builtin_dir            ; err: 0 is no suggestion; dropped by the caller
    test rax, rax
    jz .sat_out
    mov [rbp - SAT_DIR], rax
    mov rdi, rax
    mov rsi, [rbp - SAT_NAME]
    call sg_calculate
    mov [rbp - SAT_RES], rax
.sat_out:
    mov rdi, [rbp - SAT_NAME]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SAT_OBJ]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SAT_DIR]
    XDECREF_V rdi, rcx
    mov rax, [rbp - SAT_RES]
    leave
    ret
END_FUNC sg_attribute

;; ============================================================================
;; sg_import(rdi = an ImportError) -> rax = the suggestion, an owned str, or 0
;;
;; offer_suggestions_for_import_error: .name (the module) and .name_from
;; must both be exact strs; the module must be in the interpreter's modules
;; dict (PyImport_GetModule); then the closest name in dir(module).
;; ============================================================================
SIM_EXC   equ 8
SIM_FROM  equ 16            ; owned
SIM_MOD   equ 24            ; owned: the module's name, then the module
SIM_DIR   equ 32            ; owned
SIM_RES   equ 40
SIM_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sg_import, SIM_FRAME
    mov [rbp - SIM_EXC], rdi
    xor eax, eax
    mov [rbp - SIM_FROM], rax
    mov [rbp - SIM_MOD], rax
    mov [rbp - SIM_DIR], rax
    mov [rbp - SIM_RES], rax
    CSTRING rsi, "name_from"
    call sg_field
    mov [rbp - SIM_FROM], rax
    mov rdi, rax
    call sg_is_str
    test eax, eax
    jz .sim_out
    mov rdi, [rbp - SIM_EXC]
    CSTRING rsi, "name"
    call sg_field
    mov [rbp - SIM_MOD], rax
    mov rdi, rax
    call sg_is_str
    test eax, eax
    jz .sim_out
    mov rdi, [rel sys_modules_dict]
    test rdi, rdi
    jz .sim_out
    mov rsi, [rbp - SIM_MOD]
    call dict_get               ; err: 0 is no suggestion; dropped by the caller
    push rax
    sub rsp, 8
    mov rdi, [rbp - SIM_MOD]
    call obj_decref
    add rsp, 8
    pop rax
    mov qword [rbp - SIM_MOD], 0
    test rax, rax
    jz .sim_out
    mov [rbp - SIM_MOD], rax
    INCREF_V rax, rcx
    lea rdi, [rbp - SIM_MOD]
    mov esi, 1
    call builtin_dir            ; err: 0 is no suggestion; dropped by the caller
    test rax, rax
    jz .sim_out
    mov [rbp - SIM_DIR], rax
    mov rdi, rax
    mov rsi, [rbp - SIM_FROM]
    call sg_calculate
    mov [rbp - SIM_RES], rax
.sim_out:
    mov rdi, [rbp - SIM_FROM]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SIM_MOD]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SIM_DIR]
    XDECREF_V rdi, rcx
    mov rax, [rbp - SIM_RES]
    leave
    ret
END_FUNC sg_import

;; ============================================================================
;; sg_name(rdi = a NameError) -> nothing; writes its trailer, if any
;;
;; offer_suggestions_for_name_error: .name must be an exact str and the
;; exception must have a traceback; the frame searched is the innermost
;; entry's.  A search that fails writes nothing.  Otherwise, for a name that
;; is not a stdlib module, ". Did you mean: 'x'?" when there is a suggestion;
;; for one that is, ". Did you forget to import 'name'?", with the suggestion
;; before it when there is one.
;; ============================================================================
SN_EXC    equ 8
SN_NAME   equ 16            ; owned
SN_FRM    equ 24            ; owned
SN_SUG    equ 32            ; owned
SN_NREPR  equ 40            ; owned
SN_SREPR  equ 48            ; owned
SN_FRAME  equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sg_name, SN_FRAME
    mov [rbp - SN_EXC], rdi
    xor eax, eax
    mov [rbp - SN_NAME], rax
    mov [rbp - SN_FRM], rax
    mov [rbp - SN_SUG], rax
    mov [rbp - SN_NREPR], rax
    mov [rbp - SN_SREPR], rax
    CSTRING rsi, "name"
    call sg_field
    mov [rbp - SN_NAME], rax
    mov rdi, rax
    call sg_is_str
    test eax, eax
    jz .sn_out

    ; The innermost entry of a chain of real traceback objects.
    mov rax, [rbp - SN_EXC]
    mov rax, [rax + PyExceptionObject.exc_tb]
    test rax, rax
    jz .sn_out
    lea rdx, [rel traceback_type]
    cmp [rax + PyObject.ob_type], rdx
    jne .sn_out
.sn_walk:
    mov rcx, [rax + PyTracebackObject.tb_next]
    test rcx, rcx
    jz .sn_inner
    cmp [rcx + PyObject.ob_type], rdx
    jne .sn_inner
    mov rax, rcx
    jmp .sn_walk
.sn_inner:
    mov rax, [rax + PyTracebackObject.tb_frame]
    test rax, rax
    jz .sn_out
    mov [rbp - SN_FRM], rax
    INCREF_V rax, rcx

    mov rdi, [rbp - SN_FRM]
    mov rsi, [rbp - SN_NAME]
    call sg_name_search
    mov [rbp - SN_SUG], rax
    test rax, rax
    jnz .sn_found
    test edx, edx
    jnz .sn_out                 ; the search failed: no trailer at all
.sn_found:
    mov rdi, [rbp - SN_NAME]
    call sg_is_stdlib
    test eax, eax
    jnz .sn_stdlib
    mov rdi, [rbp - SN_SUG]
    test rdi, rdi
    jz .sn_out
    mov qword [rbp - SN_SUG], 0
    call sg_write_mean
    jmp .sn_out

.sn_stdlib:
    mov rdi, [rbp - SN_NAME]
    call obj_repr               ; err: 0 writes nothing
    test rax, rax
    jz .sn_out
    mov [rbp - SN_NREPR], rax
    cmp qword [rbp - SN_SUG], 0
    je .sn_forget
    mov rdi, [rbp - SN_SUG]
    call obj_repr               ; err: 0 writes nothing
    test rax, rax
    jz .sn_out
    mov [rbp - SN_SREPR], rax
    CSTRING rdi, ". Did you mean: "
    call tb_write_cstr
    mov rdi, [rbp - SN_SREPR]
    call tb_write_str
    CSTRING rdi, "? Or did you forget to import "
    jmp .sn_import
.sn_forget:
    CSTRING rdi, ". Did you forget to import "
.sn_import:
    call tb_write_cstr
    mov rdi, [rbp - SN_NREPR]
    call tb_write_str
    CSTRING rdi, "?"
    call tb_write_cstr

.sn_out:
    mov rdi, [rbp - SN_NAME]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SN_FRM]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SN_SUG]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SN_NREPR]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SN_SREPR]
    XDECREF_V rdi, rcx
    leave
    ret
END_FUNC sg_name

;; ============================================================================
;; sg_name_search(rdi = a frame object, rsi = the name) -> rax = the
;;   suggestion, an owned str, or 0; edx = 1 when the search failed (an error
;;   is pending, or a candidate was not a str), which means no trailer at all
;;
;; get_suggestions_for_name_error.  The code's local variable names first;
;; but when one of them is "self", the frame's locals have a self, and it has
;; the attribute, the answer is "self.name" outright.  A "self" missing from
;; the locals ends the search with no suggestion and no failure, as CPython's
;; does.  Then the frame's globals, then its builtins, each in its dict's
;; order.
;; ============================================================================
SNS_FRM   equ 8
SNS_NAME  equ 16
SNS_CODE  equ 24            ; owned
SNS_VARS  equ 32            ; owned
SNS_TMP   equ 40            ; owned: locals, a dict, a list
SNS_SELF  equ 48            ; owned
SNS_RES   equ 56            ; owned
SNS_FAIL  equ 64
SNS_FRAME equ 64            ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sg_name_search, SNS_FRAME
    mov [rbp - SNS_FRM], rdi
    mov [rbp - SNS_NAME], rsi
    xor eax, eax
    mov [rbp - SNS_CODE], rax
    mov [rbp - SNS_VARS], rax
    mov [rbp - SNS_TMP], rax
    mov [rbp - SNS_SELF], rax
    mov [rbp - SNS_RES], rax
    mov qword [rbp - SNS_FAIL], 1

    CSTRING rsi, "f_code"
    call sg_attr
    mov [rbp - SNS_CODE], rax
    test rax, rax
    jz .sns_out
    mov rdi, rax
    CSTRING rsi, "co_varnames"
    call sg_attr
    mov [rbp - SNS_VARS], rax
    test rax, rax
    jz .sns_out
    lea rcx, [rel tuple_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .sns_out

    ; Is "self" a local variable name?
    mov rcx, [rax + PyTupleObject.ob_size]
    mov rdx, [rax + PyTupleObject.ob_item]
.sns_self_scan:
    test rcx, rcx
    jz .sns_locals_done
    dec rcx
    mov r8, [rdx + rcx*8]
    V_TEST_PTR r8, r9
    ja .sns_self_scan
    lea r9, [rel str_type]
    cmp [r8 + PyObject.ob_type], r9
    jne .sns_self_scan
    cmp qword [r8 + PyStrObject.ob_size], 4
    jne .sns_self_scan
    cmp dword [r8 + PyStrObject.data], 'self'
    jne .sns_self_scan

    mov rdi, [rbp - SNS_FRM]
    CSTRING rsi, "f_locals"
    call sg_attr
    mov [rbp - SNS_TMP], rax
    test rax, rax
    jz .sns_out
    lea rcx, [rel dict_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .sns_out
    CSTRING rdi, "self"
    call str_from_cstr_heap
    test rax, rax
    jz .sns_out
    mov [rbp - SNS_SELF], rax
    mov rdi, [rbp - SNS_TMP]
    mov rsi, rax
    call dict_get               ; err: a failure is caught below
    push rax
    sub rsp, 8
    mov rdi, [rbp - SNS_SELF]
    call obj_decref
    add rsp, 8
    pop rax
    mov qword [rbp - SNS_SELF], 0
    test rax, rax
    jnz .sns_have_self
    cmp qword [gs:ThreadState.current_exception], 0
    jne .sns_out
    mov qword [rbp - SNS_FAIL], 0   ; no self after all: no suggestion
    jmp .sns_out
.sns_have_self:
    mov [rbp - SNS_SELF], rax
    INCREF_V rax, rcx
    mov rdi, [rbp - SNS_TMP]
    call obj_decref
    mov qword [rbp - SNS_TMP], 0
    mov rdi, [rbp - SNS_SELF]
    mov rsi, [rbp - SNS_NAME]
    call obj_getattr_opt        ; err: absent is 0 with nothing pending
    test rax, rax
    jz .sns_no_attr
    mov rdi, rax
    XDECREF_V rdi, rcx          ; any Value: self.x may be a small int
    mov rdi, [rbp - SNS_NAME]
    call sg_self_name
    mov [rbp - SNS_RES], rax
    test rax, rax
    jz .sns_out
    mov qword [rbp - SNS_FAIL], 0
    jmp .sns_out
.sns_no_attr:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .sns_out

.sns_locals_done:
    mov rdi, [rbp - SNS_VARS]
    mov rsi, [rbp - SNS_NAME]
    call sg_calculate
    test edx, edx
    jnz .sns_out
    mov [rbp - SNS_RES], rax
    test rax, rax
    jnz .sns_ok

    CSTRING rsi, "f_globals"
    call sg_search_dict
    test edx, edx
    jnz .sns_out
    mov [rbp - SNS_RES], rax
    test rax, rax
    jnz .sns_ok
    CSTRING rsi, "f_builtins"
    call sg_search_dict
    test edx, edx
    jnz .sns_out
    mov [rbp - SNS_RES], rax
.sns_ok:
    mov qword [rbp - SNS_FAIL], 0
.sns_out:
    mov rdi, [rbp - SNS_CODE]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SNS_VARS]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SNS_TMP]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SNS_SELF]
    XDECREF_V rdi, rcx
    mov rax, [rbp - SNS_RES]
    mov rdx, [rbp - SNS_FAIL]
    test rax, rax
    jz .sns_ret
    xor edx, edx
.sns_ret:
    leave
    ret

;; sg_search_dict(rsi = the frame attribute naming a dict, C string; the
;;   frame and the name are in sg_name_search's frame) -> rax = the
;;   suggestion or 0; edx = 1 when it failed.  list(d), then the search.
;;   Runs on sg_name_search's frame, so it reads its slots through rbp.
sg_search_dict:
    sub rsp, 8                  ; the return address made it 8 mod 16
    mov rdi, [rbp - SNS_FRM]
    call sg_attr
    test rax, rax
    jz .ssd_fail
    mov [rbp - SNS_TMP], rax
    lea rdi, [rel list_type]
    lea rsi, [rbp - SNS_TMP]
    mov edx, 1
    call obj_call_n             ; err: 0 is a failed search
    push rax
    sub rsp, 8
    mov rdi, [rbp - SNS_TMP]
    call obj_decref
    add rsp, 8
    pop rax
    mov qword [rbp - SNS_TMP], 0
    test rax, rax
    jz .ssd_fail
    mov [rbp - SNS_TMP], rax
    mov rdi, rax
    mov rsi, [rbp - SNS_NAME]
    call sg_calculate
    push rax
    push rdx
    mov rdi, [rbp - SNS_TMP]
    call obj_decref
    pop rdx
    pop rax
    mov qword [rbp - SNS_TMP], 0
    add rsp, 8
    ret
.ssd_fail:
    xor eax, eax
    mov edx, 1
    add rsp, 8
    ret
END_FUNC sg_name_search

;; ============================================================================
;; sg_self_name(rdi = a name, a str) -> rax = "self." + name, an owned str,
;;   or 0 with an error pending
;; ============================================================================
SSN_NAME  equ 8
SSN_BUF   equ 16
SSN_LEN   equ 24
SSN_RES   equ 32
SSN_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sg_self_name, SSN_FRAME
    mov [rbp - SSN_NAME], rdi
    mov rax, [rdi + PyStrObject.ob_size]
    add rax, 5
    mov [rbp - SSN_LEN], rax
    mov rdi, rax
    call ap_malloc
    test rax, rax
    jz .ssn_out
    mov [rbp - SSN_BUF], rax
    mov dword [rax], 'self'
    mov byte [rax + 4], '.'
    lea rdi, [rax + 5]
    mov rsi, [rbp - SSN_NAME]
    mov rdx, [rsi + PyStrObject.ob_size]
    lea rsi, [rsi + PyStrObject.data]
    call ap_memcpy
    mov rdi, [rbp - SSN_BUF]
    mov rsi, [rbp - SSN_LEN]
    call str_new_heap
    mov [rbp - SSN_RES], rax
    mov rdi, [rbp - SSN_BUF]
    call ap_free
    mov rax, [rbp - SSN_RES]
.ssn_out:
    leave
    ret
END_FUNC sg_self_name

;; ============================================================================
;; sg_calculate(rdi = the candidates, a list or a tuple, rsi = the name, an
;;   exact str) -> rax = the closest candidate, owned, or 0; edx = 1 when a
;;   candidate was not a str (CPython's PyUnicode_AsUTF8AndSize failing)
;;
;; calculate_suggestions.  Runs no Python, so the candidates are read
;; borrowed.  list and tuple share ob_size and ob_item.
;; ============================================================================
SC_SEQ    equ 8
SC_NAME   equ 16
SC_I      equ 24
SC_BEST   equ 32
SC_BESTD  equ 40
SC_MAXD   equ 48
SC_ITEM   equ 56
SC_BUF    equ 64 + SG_MAX_STR * 8   ; the row, SG_MAX_STR qwords
SC_FRAME  equ SC_BUF            ; + 0 pushes = 384, 16-aligned
DEF_FUNC_LOCAL sg_calculate, SC_FRAME
    mov [rbp - SC_SEQ], rdi
    mov [rbp - SC_NAME], rsi
    mov qword [rbp - SC_BEST], 0
    mov rax, 0x7fffffffffffffff
    mov [rbp - SC_BESTD], rax
    cmp qword [rdi + PyListObject.ob_size], SG_MAX_ITEMS
    jge .sc_none
    mov qword [rbp - SC_I], 0
.sc_loop:
    mov rax, [rbp - SC_SEQ]
    mov rcx, [rbp - SC_I]
    cmp rcx, [rax + PyListObject.ob_size]
    jge .sc_done
    mov rax, [rax + PyListObject.ob_item]
    mov rdi, [rax + rcx*8]
    mov [rbp - SC_ITEM], rdi
    V_TEST_PTR rdi, rdx
    ja .sc_fail
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel str_type]
    cmp rdi, rsi
    je .sc_str
    call type_is_subtype
    test eax, eax
    jz .sc_fail
.sc_str:
    ; The name itself is skipped.
    mov rsi, [rbp - SC_NAME]
    mov rdi, [rbp - SC_ITEM]
    mov rcx, [rsi + PyStrObject.ob_size]
    cmp rcx, [rdi + PyStrObject.ob_size]
    jne .sc_measure
    lea rsi, [rsi + PyStrObject.data]
    lea rdi, [rdi + PyStrObject.data]
    repe cmpsb
    je .sc_next
.sc_measure:
    ; No more than a third of the characters involved may change, and a
    ; distance already beaten is not worth finding.
    mov rax, [rbp - SC_NAME]
    mov rax, [rax + PyStrObject.ob_size]
    mov rdx, [rbp - SC_ITEM]
    add rax, [rdx + PyStrObject.ob_size]
    add rax, 3
    add rax, rax
    xor edx, edx
    mov ecx, 6
    div rcx
    mov rcx, [rbp - SC_BESTD]
    dec rcx
    cmp rax, rcx
    cmovg rax, rcx
    mov [rbp - SC_MAXD], rax
    mov rdi, [rbp - SC_NAME]
    mov rsi, [rdi + PyStrObject.ob_size]
    lea rdi, [rdi + PyStrObject.data]
    mov rcx, [rbp - SC_ITEM]
    lea rdx, [rcx + PyStrObject.data]
    mov rcx, [rcx + PyStrObject.ob_size]
    mov r8, [rbp - SC_MAXD]
    lea r9, [rbp - SC_BUF]
    call sg_levenshtein
    cmp rax, [rbp - SC_MAXD]
    jg .sc_next
    cmp qword [rbp - SC_BEST], 0
    je .sc_take
    cmp rax, [rbp - SC_BESTD]
    jge .sc_next
.sc_take:
    mov rcx, [rbp - SC_ITEM]
    mov [rbp - SC_BEST], rcx
    mov [rbp - SC_BESTD], rax
.sc_next:
    inc qword [rbp - SC_I]
    jmp .sc_loop
.sc_done:
    mov rax, [rbp - SC_BEST]
    test rax, rax
    jz .sc_none
    INCREF_V rax, rcx
    mov rax, [rbp - SC_BEST]
    xor edx, edx
    leave
    ret
.sc_none:
    xor eax, eax
    xor edx, edx
    leave
    ret
.sc_fail:
    xor eax, eax
    mov edx, 1
    leave
    ret
END_FUNC sg_calculate

;; ============================================================================
;; sg_levenshtein(rdi = a, rsi = its length, rdx = b, rcx = its length,
;;   r8 = the largest distance of interest, r9 = a row of SG_MAX_STR qwords)
;;   -> rax = the distance, or r8 + 1 once it is certain to exceed r8
;;
;; levenshtein_distance, unsigned throughout as CPython's size_t is: common
;; prefix and suffix trimmed, one row updated in place, and the row's
;; minimum checked against the limit after each pass.  A substitution costs
;; nothing for the same byte, 1 for an ASCII case flip, 2 otherwise; an
;; insertion or deletion 2.  Calls nothing.
;; ============================================================================
DEF_FUNC_LOCAL sg_levenshtein
    push rbx                    ; result
    push r12                    ; this row's minimum
    push r13                    ; b's byte for this row
    push r14                    ; distance
    push r15                    ; scratch
    cmp rdi, rdx
    je .lv_zero
.lv_prefix:
    test rsi, rsi
    jz .lv_suffix
    test rcx, rcx
    jz .lv_suffix
    movzx eax, byte [rdi]
    cmp al, [rdx]
    jne .lv_suffix
    inc rdi
    dec rsi
    inc rdx
    dec rcx
    jmp .lv_prefix
.lv_suffix:
    test rsi, rsi
    jz .lv_empty
    test rcx, rcx
    jz .lv_empty
    movzx eax, byte [rdi + rsi - 1]
    cmp al, [rdx + rcx - 1]
    jne .lv_sized
    dec rsi
    dec rcx
    jmp .lv_suffix
.lv_empty:
    lea rax, [rsi + rcx]
    add rax, rax
    jmp .lv_out
.lv_sized:
    cmp rsi, SG_MAX_STR
    ja .lv_over
    cmp rcx, SG_MAX_STR
    ja .lv_over
    cmp rcx, rsi                ; the shorter one is the row
    jae .lv_ordered
    xchg rdi, rdx
    xchg rsi, rcx
.lv_ordered:
    mov rax, rcx
    sub rax, rsi
    add rax, rax
    cmp rax, r8
    ja .lv_over
    xor r11d, r11d
.lv_init:
    cmp r11, rsi
    jae .lv_rows
    lea rax, [r11*2 + SG_MOVE]
    mov [r9 + r11*8], rax
    inc r11
    jmp .lv_init
.lv_rows:
    xor ebx, ebx
    xor r10d, r10d
.lv_row:
    cmp r10, rcx
    jae .lv_done
    movzx r13d, byte [rdx + r10]
    lea r14, [r10*2]
    mov rbx, r14
    mov r12, -1
    xor r11d, r11d
.lv_col:
    cmp r11, rsi
    jae .lv_row_end
    movzx r15d, byte [rdi + r11]
    mov eax, r13d
    xor eax, r15d
    test eax, 31
    jnz .lv_c2                  ; not the same letter in either case
    cmp r13b, r15b
    je .lv_c0
    mov eax, r13d
    cmp al, 'A'
    jb .lv_low_a
    cmp al, 'Z'
    ja .lv_low_a
    or al, 0x20
.lv_low_a:
    cmp r15b, 'A'
    jb .lv_low_b
    cmp r15b, 'Z'
    ja .lv_low_b
    or r15b, 0x20
.lv_low_b:
    cmp al, r15b
    jne .lv_c2
    mov eax, 1
    jmp .lv_cost
.lv_c0:
    xor eax, eax
    jmp .lv_cost
.lv_c2:
    mov eax, SG_MOVE
.lv_cost:
    add rax, r14                ; substitute
    mov r14, [r9 + r11*8]       ; the row above, this column
    mov r15, rbx
    cmp r15, r14
    cmova r15, r14
    add r15, SG_MOVE            ; insert or delete
    mov rbx, r15
    cmp rbx, rax
    cmova rbx, rax
    mov [r9 + r11*8], rbx
    cmp rbx, r12
    cmovb r12, rbx
    inc r11
    jmp .lv_col
.lv_row_end:
    cmp r12, r8
    ja .lv_over
    inc r10
    jmp .lv_row
.lv_done:
    mov rax, rbx
    jmp .lv_out
.lv_zero:
    xor eax, eax
    jmp .lv_out
.lv_over:
    lea rax, [r8 + 1]
.lv_out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sg_levenshtein

;; ============================================================================
;; sg_is_stdlib(rdi = a name, a str) -> eax = 1 when it is one of
;;   sys.stdlib_module_names
;; ============================================================================
SIS_NAME  equ 8
SIS_PTR   equ 16
SIS_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sg_is_stdlib, SIS_FRAME
    mov [rbp - SIS_NAME], rdi
    lea rax, [rel stdlib_module_names_table]
    mov [rbp - SIS_PTR], rax
.sis_loop:
    mov rax, [rbp - SIS_PTR]
    mov rsi, [rax]
    test rsi, rsi
    jz .sis_no
    mov rdi, [rbp - SIS_NAME]
    lea rdi, [rdi + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .sis_yes
    add qword [rbp - SIS_PTR], 8
    jmp .sis_loop
.sis_yes:
    mov eax, 1
    leave
    ret
.sis_no:
    xor eax, eax
    leave
    ret
END_FUNC sg_is_stdlib

;; ============================================================================
;; sg_field(rdi = an exception, rsi = a field name, C string) -> rax = the
;;   field's value, owned, or 0 when it is unset
;;
;; AttributeError's name and obj, NameError's name, and ImportError's name
;; and name_from live in the instance dict.  A lookup that fails is dropped
;; by tb_write_suggestion with everything else.
;; ============================================================================
SF_DICT   equ 8
SF_KEY    equ 16
SF_VAL    equ 24
SF_FRAME  equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sg_field, SF_FRAME
    mov rax, [rdi + PyExceptionObject.exc_dict]
    test rax, rax
    jz .sf_none
    mov [rbp - SF_DICT], rax
    mov rdi, rsi
    call str_from_cstr_heap
    test rax, rax
    jz .sf_none
    mov [rbp - SF_KEY], rax
    mov rdi, [rbp - SF_DICT]
    mov rsi, rax
    call dict_get               ; err: a failure is dropped by the caller
    mov [rbp - SF_VAL], rax
    test rax, rax
    jz .sf_release
    INCREF_V rax, rcx
.sf_release:
    mov rdi, [rbp - SF_KEY]
    call obj_decref
    mov rax, [rbp - SF_VAL]
    leave
    ret
.sf_none:
    xor eax, eax
    leave
    ret
END_FUNC sg_field

;; ============================================================================
;; sg_attr(rdi = an object, rsi = an attribute name, C string) -> rax = the
;;   attribute, owned, or 0 (absent, or with an error pending)
;; ============================================================================
SA_OBJ    equ 8
SA_KEY    equ 16
SA_VAL    equ 24
SA_FRAME  equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sg_attr, SA_FRAME
    mov [rbp - SA_OBJ], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    test rax, rax
    jz .sa_out
    mov [rbp - SA_KEY], rax
    mov rdi, [rbp - SA_OBJ]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 is absent or failed; the caller asks which
    mov [rbp - SA_VAL], rax
    mov rdi, [rbp - SA_KEY]
    call obj_decref
    mov rax, [rbp - SA_VAL]
.sa_out:
    leave
    ret
END_FUNC sg_attr

;; ============================================================================
;; sg_is_str(rdi = a Value or 0) -> eax = 1 when it is an exact str
;; (PyUnicode_CheckExact).  Calls nothing.
;; ============================================================================
DEF_FUNC_BARE sg_is_str
    xor eax, eax
    V_TEST_PTR rdi, rcx
    ja .sis_out
    lea rcx, [rel str_type]
    cmp [rdi + PyObject.ob_type], rcx
    sete al
.sis_out:
    ret
END_FUNC sg_is_str
