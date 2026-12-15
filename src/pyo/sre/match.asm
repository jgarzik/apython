; sre_match.asm - SRE_Match type implementation
; Provides group/groups/groupdict/start/end/span methods and
; re/string/pos/endpos/lastindex/lastgroup/regs attributes.

%include "macros.inc"
%include "object.inc"
%include "sre.inc"

extern dict_get
extern dict_set
extern set_exception
extern ap_malloc
extern ap_free
extern ap_memcpy
extern obj_decref
extern str_from_cstr_heap
extern str_new_heap
extern dict_new
extern tuple_new
extern exc_TypeError_type
extern exc_IndexError_type
extern str_type
extern type_type
extern builtin_func_new
extern sre_utf8_codepoint_to_byte
extern method_new
extern sre_strcmp

;; ============================================================================
;; sre_match_new(SRE_State* state, SRE_PatternObject* pattern,
;;               PyStrObject* string) -> SRE_MatchObject*
;; Create a match object from a successful match state.
;; ============================================================================
MN_STATE    equ 8
MN_PAT      equ 16
MN_STR      equ 24
MN_FRAME    equ 24          ; + 3 pushes = 48

DEF_FUNC sre_match_new, MN_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - MN_STATE], rdi
    mov [rbp - MN_PAT], rsi
    mov [rbp - MN_STR], rdx

    ; Calculate marks count (groups * 2 + 2 for group 0)
    mov eax, [rsi + SRE_PatternObject.groups]
    lea ecx, [eax + 1]
    shl ecx, 1                 ; marks_count = (groups + 1) * 2
    mov r12d, ecx              ; r12 = marks count

    ; Allocate match object: base size + marks array
    lea edi, [r12*8]
    add edi, SRE_MatchObject_size
    call ap_malloc
    mov rbx, rax               ; rbx = match object

    ; Initialize header
    INIT_OBJ_RC rbx
    lea rax, [rel sre_match_type]
    mov [rbx + PyObject.ob_type], rax

    ; Set fields
    mov rax, [rbp - MN_PAT]
    mov [rbx + SRE_MatchObject.pattern], rax
    INCREF rax

    mov rax, [rbp - MN_STR]
    mov [rbx + SRE_MatchObject.string], rax
    INCREF rax

    mov rdi, [rbp - MN_STATE]
    mov rax, [rdi + SRE_State.str_begin]
    mov [rbx + SRE_MatchObject.str_begin], rax

    ; pos = original_pos (the pos argument passed to match/search)
    mov rax, [rdi + SRE_State.original_pos]
    mov [rbx + SRE_MatchObject.pos], rax

    ; endpos
    mov rdi, [rbp - MN_STATE]
    mov rax, [rdi + SRE_State.codepoint_buf]
    test rax, rax
    jnz .mn_unicode_endpos
    mov rax, [rdi + SRE_State.str_end]
    sub rax, [rdi + SRE_State.str_begin]
    jmp .mn_set_endpos
.mn_unicode_endpos:
    mov rax, [rdi + SRE_State.codepoint_len]
.mn_set_endpos:
    mov [rbx + SRE_MatchObject.endpos], rax

    ; lastindex
    mov rdi, [rbp - MN_STATE]
    mov rax, [rdi + SRE_State.lastindex]
    mov [rbx + SRE_MatchObject.lastindex], rax

    ; lastgroup: look up indexgroup[lastindex] if available
    mov qword [rbx + SRE_MatchObject.lastgroup], 0
    mov rax, [rbp - MN_STATE]
    mov rcx, [rax + SRE_State.lastindex]
    test rcx, rcx
    jle .mn_no_lastgroup
    ; Check if pattern has indexgroup tuple
    mov rax, [rbp - MN_PAT]
    mov rax, [rax + SRE_PatternObject.indexgroup]
    test rax, rax
    jz .mn_no_lastgroup
    ; Bounds check: lastindex < tuple.ob_size
    cmp rcx, [rax + PyVarObject.ob_size]
    jge .mn_no_lastgroup
    ; indexgroup tuple: payloads/tags arrays
    mov r8, [rax + PyTupleObject.ob_item]
    mov rax, [r8 + rcx*8]
    V_TEST_PTR rax, rdx
    ja .mn_no_lastgroup         ; None or non-string → NULL
    INCREF rax
    mov [rbx + SRE_MatchObject.lastgroup], rax
.mn_no_lastgroup:

    ; marks_count
    mov [rbx + SRE_MatchObject.marks_count], r12

    ; Copy marks: group 0 = (str_start, str_pos), then from state marks
    mov rdi, [rbp - MN_STATE]

    ; Mark 0 = match start position
    mov rax, [rdi + SRE_State.str_start]
    lea rcx, [rbx + SRE_MatchObject.marks]
    mov [rcx], rax

    ; Mark 1 = match end position
    mov rax, [rdi + SRE_State.str_pos]
    mov [rcx + 8], rax

    ; Copy state marks to match.marks[2..] (group 1+ data)
    ; State marks[0] = MARK 0 from bytecode = group 1 start
    ; State marks[1] = MARK 1 from bytecode = group 1 end
    ; etc. These go into match.marks[2..] (after group 0 pair)
    mov r13, [rdi + SRE_State.marks_size]
    test r13, r13
    je .mn_no_marks

    ; Source: state marks from index 0
    mov rsi, [rdi + SRE_State.marks]
    lea rdi, [rcx + 16]       ; destination: after group 0 marks

    ; Count: min(state.marks_size, r12 - 2)
    mov rcx, r12
    sub rcx, 2
    cmp r13, rcx
    jle .mn_use_state_count
    mov r13, rcx
.mn_use_state_count:
    test r13, r13
    jle .mn_no_marks
    shl r13, 3                 ; bytes
    mov rdx, r13
    call ap_memcpy

    ; Initialize any remaining marks to -1
    jmp .mn_init_remaining

.mn_no_marks:
    ; Initialize all marks after group 0 to -1
    lea rdi, [rbx + SRE_MatchObject.marks + 16]
    mov rcx, r12
    sub rcx, 2
    test rcx, rcx
    jle .mn_done
.mn_fill_neg1:
    mov qword [rdi], -1
    add rdi, 8
    dec rcx
    jnz .mn_fill_neg1
    jmp .mn_done

.mn_init_remaining:
    ; Fill remaining marks (beyond what was copied) with -1
    ; r13 = bytes copied, r12 = total marks_count
    lea rdi, [rbx + SRE_MatchObject.marks + 16]
    add rdi, r13               ; past copied marks
    mov rcx, r12
    sub rcx, 2
    shl rcx, 3                ; total needed bytes
    sub rcx, r13              ; remaining bytes
    shr rcx, 3                ; remaining entries
    test rcx, rcx
    jle .mn_done
.mn_fill_remaining:
    mov qword [rdi], -1
    add rdi, 8
    dec rcx
    jnz .mn_fill_remaining
.mn_done:
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_match_new

;; ============================================================================
;; sre_match_dealloc(rdi = PyObject *self) -> void
;; ============================================================================
DEF_FUNC_LOCAL sre_match_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + SRE_MatchObject.pattern]
    test rdi, rdi
    jz .no_pat
    call obj_decref
.no_pat:

    mov rdi, [rbx + SRE_MatchObject.string]
    test rdi, rdi
    jz .no_str
    call obj_decref
.no_str:

    mov rdi, [rbx + SRE_MatchObject.lastgroup]
    test rdi, rdi
    jz .no_lg
    call obj_decref
.no_lg:

    mov rdi, rbx
    call ap_free

    pop rbx
    leave
    ret
END_FUNC sre_match_dealloc

;; ============================================================================
;; sre_match_repr(PyObject* self) -> PyObject*
;;
;; Formats "<re.Match object; span=(1, 2), match='b'>".
;;
;; CPython's format string is "%.50R" for the matched text, which truncates
;; the REPR to fifty code points and does not mark that it did -- a long
;; match loses its closing quote, and that is the answer to reproduce.
;; ============================================================================
MRP_SELF equ 8
MRP_TEXT equ 16         ; the group-0 string
MRP_REPR equ 24         ; and its repr
MRP_END  equ 32         ; where the next byte goes
MRP_BUF  equ 416        ; 384 bytes: the fixed parts, two numbers, 50 points
MRP_FRAME equ 432           ; + 0 pushes = 432, 16-aligned
DEF_FUNC_LOCAL sre_match_repr, MRP_FRAME
    mov [rbp - MRP_SELF], rdi
    mov qword [rbp - MRP_TEXT], 0
    mov qword [rbp - MRP_REPR], 0

    lea rdi, [rbp - MRP_BUF]
    CSTRING rsi, "<re.Match object; span=("
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - MRP_SELF]
    mov rsi, [rcx + SRE_MatchObject.marks]
    extern msg_append_i64
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, ", "
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - MRP_SELF]
    mov rsi, [rcx + SRE_MatchObject.marks + 8]
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, "), match="
    call rbt_append_cstr
    mov [rbp - MRP_END], rax

    ; The matched text, through the same accessor group(0) uses -- which is
    ; what makes a bytes subject answer b'...' rather than a decoded str.
    mov rdi, [rbp - MRP_SELF]
    xor esi, esi
    call sre_match_get_group_str    ; err: group 0 always exists
    V_TEST_PTR rax, rdx
    ja .mrp_no_text
    mov [rbp - MRP_TEXT], rax
    mov rdi, rax
    extern obj_repr
    call obj_repr               ; err: 0 checked below
    ERR_NULL .mrp_no_text
    mov [rbp - MRP_REPR], rax

    ; Fifty CODE POINTS of it, which for anything non-ASCII is more bytes.
    mov rcx, [rax + PyStrObject.ob_length]
    cmp rcx, 50
    jbe .mrp_whole
    mov rdi, rax
    mov esi, 50
    extern str_cp_offset
    call str_cp_offset
    mov rdx, rax
    jmp .mrp_copy
.mrp_whole:
    mov rdx, [rax + PyStrObject.ob_size]
.mrp_copy:
    mov rsi, [rbp - MRP_REPR]
    lea rsi, [rsi + PyStrObject.data]
    mov rdi, [rbp - MRP_END]
    add [rbp - MRP_END], rdx
    call ap_memcpy

.mrp_no_text:
    mov rdi, [rbp - MRP_END]
    CSTRING rsi, ">"
    call rbt_append_cstr

    lea rdi, [rbp - MRP_BUF]
    call str_from_cstr_heap
    mov [rbp - MRP_END], rax
    mov rdi, [rbp - MRP_REPR]
    test rdi, rdi
    jz .mrp_no_repr
    call obj_decref
.mrp_no_repr:
    mov rdi, [rbp - MRP_TEXT]
    test rdi, rdi
    jz .mrp_done
    call obj_decref
.mrp_done:
    mov rax, [rbp - MRP_END]
    leave
    ret
END_FUNC sre_match_repr

;; ============================================================================
;; sre_match_bool(PyObject* self) -> i64 (0 or 1)
;; Match objects are always truthy.
;; ============================================================================
DEF_FUNC_BARE_LOCAL sre_match_bool
    mov eax, 1
    ret
END_FUNC sre_match_bool

;; ============================================================================
;; match_data_base(rdi = the match) -> rax = the subject's data, rdx = its
;; length in bytes
;;
;; str_begin is cached at match time and a MUTABLE subject moves: a bytearray
;; that is cleared and refilled leaves the match pointing into freed memory.
;; The subject itself is held by the match, so the pointer is taken from it
;; here, every time.
;; ============================================================================
DEF_FUNC_LOCAL match_data_base
    mov rax, [rdi + SRE_MatchObject.string]
    test rax, rax
    jz .mdb_cached
    push rdi
    sub rsp, 8
    mov rdi, rax
    extern bytes_like_ptr_len
    call bytes_like_ptr_len     ; rax = data, r10 = length, ecx = 1
    add rsp, 8
    pop rdi
    test ecx, ecx
    jz .mdb_str
    mov rdx, r10
    leave
    ret
.mdb_str:
    ; A str: its data is inline and cannot move.
    mov rax, [rdi + SRE_MatchObject.string]
    mov rdx, [rax + PyStrObject.ob_size]
    add rax, PyStrObject.data
    leave
    ret
.mdb_cached:
    mov rax, [rdi + SRE_MatchObject.str_begin]
    xor edx, edx
    leave
    ret
END_FUNC match_data_base

;; ============================================================================
;; Helper: get substring for a group index
;; sre_match_get_group_str(SRE_MatchObject* self, i64 group_idx) -> (rax, edx)
;; Fails: 0
;; Returns string for the group, or None if unmatched.  The one failure is an
;; index the pattern has no group for: IndexError, and (0, 0).
;; ============================================================================
SMG_VIEW  equ Py_buffer_size
SMG_FRAME equ Py_buffer_size    ; 96 + 4 pushes = 128, 16-aligned
DEF_FUNC sre_match_get_group_str, SMG_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi               ; self

    ; Validate group index
    mov rax, [rbx + SRE_MatchObject.pattern]
    mov ecx, [rax + SRE_PatternObject.groups]
    inc ecx                     ; groups + 1 (includes group 0)
    cmp rsi, rcx
    jae .group_out_of_range

    ; Get marks for this group
    shl rsi, 1                  ; mark_start = group * 2
    lea rax, [rbx + SRE_MatchObject.marks]
    mov r12, [rax + rsi*8]     ; start pos (codepoint index)
    mov r13, [rax + rsi*8 + 8] ; end pos (codepoint index)

    cmp r12, -1
    je .group_none
    cmp r13, -1
    je .group_none

    ; A BYTES subject is byte-indexed, so it takes the ASCII path whatever
    ; the values are, and answers bytes.
    mov rax, [rbx + SRE_MatchObject.pattern]
    mov r14, [rax + SRE_PatternObject.is_bytes]
    test r14, r14
    jnz .group_bytes

    ; O(1) ASCII check: ob_size (bytes) equals ob_length (code points) iff
    ; every byte is below 0x80, avoiding a full-subject scan per m.group(n).
    mov rdi, [rbx + SRE_MatchObject.string]
    mov rax, [rdi + PyStrObject.ob_size]
    cmp rax, [rdi + PyStrObject.ob_length]
    jne .group_unicode

.group_ascii:
    ; ASCII mode: byte index = codepoint index.
    mov rdi, rbx
    call match_data_base        ; rax = data, rdx = length
    mov rdi, rax
    add rdi, r12
    mov rsi, r13
    sub rsi, r12
    mov rax, [rbx + SRE_MatchObject.pattern]
    mov edx, [rax + SRE_PatternObject.is_bytes]
    extern sre_new_slice
    call sre_new_slice
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.group_bytes:
    mov rdi, [rbx + SRE_MatchObject.string]
    call bytes_like_ptr_len
    test ecx, ecx
    jnz .group_bytes_slice
    mov rdi, [rbx + SRE_MatchObject.string]
    lea rsi, [rbp - SMG_VIEW]
    mov qword [rsi + Py_buffer.obj], 0
    xor edx, edx                ; PyBUF_SIMPLE
    extern PyObject_GetBuffer
    call PyObject_GetBuffer     ; err: negative return checked below -> .group_fail
    test eax, eax
    js .group_fail
    mov r8, [rbp - SMG_VIEW + Py_buffer.len]
    cmp r12, r8
    cmova r12, r8
    cmp r13, r8
    cmova r13, r8
    cmp r13, r12
    cmovb r13, r12
    mov rdi, [rbp - SMG_VIEW + Py_buffer.buf]
    add rdi, r12
    mov rsi, r13
    sub rsi, r12
    mov edx, 1
    call sre_new_slice
    push rax
    sub rsp, 8
    lea rdi, [rbp - SMG_VIEW]
    extern PyBuffer_Release
    call PyBuffer_Release
    add rsp, 8
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.group_bytes_slice:
    cmp r12, r10
    cmova r12, r10
    cmp r13, r10
    cmova r13, r10
    cmp r13, r12
    cmovb r13, r12
    mov rdi, rax
    add rdi, r12
    mov rsi, r13
    sub rsi, r12
    mov edx, 1
    call sre_new_slice
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.group_fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.group_unicode:
    ; Unicode mode: use shared UTF-8 walker to find byte offsets
    mov rax, [rbx + SRE_MatchObject.string]
    mov rsi, [rax + PyStrObject.ob_size]   ; total byte length
    lea rdi, [rax + PyStrObject.data]

    ; Find byte offset for start codepoint index (r12)
    mov rdx, r12               ; target = start codepoint idx
    xor ecx, ecx               ; start_byte = 0
    xor r8d, r8d               ; start_cp = 0
    push rdi                   ; save str ptr
    push rsi                   ; save byte len
    call sre_utf8_codepoint_to_byte
    mov r14, rax               ; r14 = start byte offset

    ; Find byte offset for end codepoint index (r13)
    pop rsi                    ; restore byte len
    pop rdi                    ; restore str ptr
    mov rdx, r13               ; target = end codepoint idx
    mov rcx, r14               ; start_byte = start offset
    mov r8, r12                ; start_cp = start idx
    call sre_utf8_codepoint_to_byte
    ; rax = end byte offset, r14 = start byte offset

    ; Create substring from byte offsets, from the live data -- see the note
    ; at .group_ascii.
    push rax
    sub rsp, 8
    mov rdi, rbx
    call match_data_base
    add rsp, 8
    mov rdi, rax
    pop rax
    add rdi, r14
    mov rsi, rax
    sub rsi, r14
    call str_new_heap
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.group_none:
    xor eax, eax
    RET_NONE
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.group_out_of_range:
    SET_EXC exc_IndexError_type, "no such group"
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_match_get_group_str

;; ============================================================================
;; sre_match_resolve_group_idx(rdi=self, rsi=group_arg Value)
;;   -> rsi = int_idx, rax = 0
;; Fails: -1
;; Resolve a group argument: int or __index__ converts to index; otherwise
;; looks up in pattern.groupindex (propagating unhashable/hash errors, and
;; raising IndexError("no such group") on miss).
;; ============================================================================
RGI_SELF  equ 8
RGI_ARG   equ 16
RGI_EXC   equ 24
RGI_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sre_match_resolve_group_idx, RGI_FRAME
    ; Int immediate → decode and return
    V_IS_INT rsi, rdx
    jae .rgi_int

    ; Non-pointer immediate (None/float/etc.) -> groupindex lookup
    V_TEST_PTR rsi, rdx
    ja .rgi_str_lookup

    mov rax, [rsi + PyObject.ob_type]
    extern int_type
    IS_TYPE rax, int_type
    je .rgi_heap_int
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .rgi_heap_int

    ; Str (or str subclass) -> groupindex lookup directly (skip __index__).
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .rgi_str_lookup
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .rgi_str_lookup

    ; Any other heap object: try __index__; if absent, fall through to
    ; groupindex dict lookup so unhashable keys (e.g. m[[]]) raise TypeError
    ; and custom __hash__ errors propagate as in CPython.
    mov [rbp - RGI_SELF], rdi
    mov [rbp - RGI_ARG], rsi
    mov rdi, rsi
    CSTRING rsi, "__index__"
    DUNDER_EXC_SAVE [rbp - RGI_EXC]
    extern dunder_call_1
    call dunder_call_1          ; err: 0 = absent or raised, checked below
    test rax, rax
    jnz .rgi_got_index
    DUNDER_RAISED [rbp - RGI_EXC], .rgi_prop_err
    mov rdi, [rbp - RGI_SELF]
    mov rsi, [rbp - RGI_ARG]
    jmp .rgi_str_lookup
.rgi_got_index:
    V_IS_INT rax, rdx
    jae .rgi_idx_imm
    V_TEST_PTR rax, rdx
    ja .rgi_idx_bad
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, int_type
    je .rgi_idx_heap
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz .rgi_idx_bad_decref
.rgi_idx_heap:
    push rax
    sub rsp, 8
    mov rdi, rax
    extern int_fits_i64
    call int_fits_i64
    test eax, eax
    jz .rgi_idx_ovf
    mov rdi, [rsp + 8]
    extern int_to_i64
    call int_to_i64
    mov [rsp], rax
    mov rdi, [rsp + 8]
    call obj_decref
    mov rsi, [rsp]
    add rsp, 16
    jmp .rgi_done
.rgi_idx_imm:
    V_TO_I64 rax
    mov rsi, rax
    jmp .rgi_done
.rgi_idx_ovf:
    mov rdi, [rsp + 8]
    call obj_decref
    add rsp, 16
    jmp .rgi_type_error
.rgi_idx_bad_decref:
    mov rdi, rax
    call obj_decref
.rgi_idx_bad:
    SET_EXC exc_TypeError_type, "__index__ returned non-int"
.rgi_prop_err:
    mov rax, -1
    leave
    ret

.rgi_str_lookup:
    push rdi                    ; save self
    sub rsp, 8                  ; 16-align across dict_get / val_to_i64 / DECREF_V
    mov rdi, [rdi + SRE_MatchObject.pattern]
    mov rdi, [rdi + SRE_PatternObject.groupindex]
    test rdi, rdi
    jz .rgi_no_group_pop

    ; dict_get(groupindex, key Value) -> owned Value or 0
    call dict_get       ; err: tested at .rgi_miss
    test rax, rax
    jz .rgi_miss
    ; group_idx = int Value (immediate or boxed heap int)
    push rax
    sub rsp, 8
    mov rdi, rax
    extern val_to_i64
    call val_to_i64
    mov [rsp], rax              ; save decoded group index across DECREF_V
    mov rdi, [rsp + 8]
    DECREF_V rdi, rcx
    mov rsi, [rsp]
    add rsp, 32                 ; drop saved idx, owned Value, align pad, self
.rgi_done:
    xor eax, eax
    leave
    ret
.rgi_int:
    V_TO_I64 rsi
    jmp .rgi_done
.rgi_heap_int:
    mov rdi, rsi
    call int_fits_i64
    test eax, eax
    jz .rgi_type_error
    mov rdi, rsi
    call int_to_i64
    mov rsi, rax
    jmp .rgi_done

.rgi_no_group_pop:
.rgi_no_group_pop2:             ; self is still pushed; leave drops it
.rgi_type_error:
    SET_EXC exc_IndexError_type, "no such group"
    mov rax, -1
    leave
    ret
.rgi_miss:
    ; No such name -- or the key could not be hashed or compared, and that
    ; error is the answer: m[[]] is a TypeError, as CPython's is.
    cmp qword [gs:ThreadState.current_exception], 0
    je .rgi_no_group_pop2
    mov rax, -1
    leave
    ret
END_FUNC sre_match_resolve_group_idx

;; ============================================================================
;; sre_match_group_method(rdi = args, rsi = nargs) -> rax = str/None/tuple Value or 0
;; group(*args) — return one or more subgroups of the match.
;; group() or group(0) returns entire match.
;; group(n) returns nth group.
;; group(a, b, ...) returns tuple.
;; ============================================================================
MG_TUPLE equ 8              ; the result tuple of the several-group form
MG_I     equ 16             ; its fill index, across the calls
MG_FRAME equ 24             ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sre_match_group_method, MG_FRAME
    ; rdi = args (fat array), rsi = nargs
    push rbx
    push r12
    push r13

    mov rbx, [rdi]             ; self = args[0] payload
    lea r12, [rdi + ARG1]         ; user args start at args[1]
    lea r13, [rsi - 1]         ; user nargs

    ; No args: return group(0)
    test r13, r13
    jz .group_zero

    ; One arg: return single group
    cmp r13, 1
    je .group_single

    ; Multiple args: return tuple
    mov edi, r13d
    call tuple_new
    mov [rbp - MG_TUPLE], rax  ; save tuple

    xor ecx, ecx               ; index
.group_multi_loop:
    cmp rcx, r13
    jge .group_multi_done
    mov [rbp - MG_I], rcx
    ; Get group index from args (may be string or int)
    mov rax, rcx
    shl rax, 3                 ; one Value per slot
    mov rsi, [r12 + rax]       ; group arg Value
    mov rdi, rbx
    call sre_match_resolve_group_idx
    ERR_M1 .group_fail_tuple
    ; rsi = resolved int index
    mov rdi, rbx
    call sre_match_get_group_str
    ERR_NULL .group_fail_tuple
    ; rax = group Value
    mov rcx, [rbp - MG_I]
    ; Set in tuple: tuple.ob_item[rcx] = rax
    mov rdi, [rbp - MG_TUPLE]
    ; INCREF if needed
    ; No INCREF: get_group_str hands over a reference of its own, and the
    ; tuple slot takes it.  One taken on top leaked every group asked for.
    ; Write Value into tuple
    mov rsi, [rdi + PyTupleObject.ob_item]
    mov [rsi + rcx * 8], rax
    inc rcx
    jmp .group_multi_loop

.group_multi_done:
    mov rax, [rbp - MG_TUPLE]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.group_zero:
    mov rdi, rbx
    xor esi, esi               ; group 0
    call sre_match_get_group_str    ; err: group 0 always exists
    pop r13
    pop r12
    pop rbx
    leave
    ret

.group_single:
    mov rsi, [r12]             ; group arg Value
    mov rdi, rbx
    call sre_match_resolve_group_idx
    ERR_M1 .group_fail
    ; rsi = resolved int index
    mov rdi, rbx
    call sre_match_get_group_str    ; err: its 0 is this method's own
    pop r13
    pop r12
    pop rbx
    leave
    ret

.group_fail_tuple:
    ; The tuple being filled is this frame's; the slots not reached yet are
    ; zero.
    mov rdi, [rbp - MG_TUPLE]
    call obj_decref
.group_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_match_group_method

;; ============================================================================
;; sre_match_groups_method(rdi = args, rsi = nargs) -> rax = tuple Value
;; groups(default=None) — return all groups as a tuple.
;; ============================================================================
GS_DEFAULT     equ 8
GS_DEFAULT_TAG equ 16
GS_I           equ 24            ; the group being filled, across the call
GS_FRAME       equ 24            ; + 5 pushes = 64, 16-aligned

DEF_FUNC_LOCAL sre_match_groups_method, GS_FRAME
    ; rdi = args (fat array), rsi = nargs
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, [rdi]             ; self = args[0] payload
    lea r12, [rdi + ARG1]         ; user args
    lea r13, [rsi - 1]         ; user nargs

    ; default arg (default = None)
    xor eax, eax
    RET_NONE
    cmp r13, 1
    jb .groups_no_default
    mov rax, [r12]             ; default Value
.groups_no_default:
    mov [rbp - GS_DEFAULT], rax

    ; Get number of groups
    mov rax, [rbx + SRE_MatchObject.pattern]
    mov ecx, [rax + SRE_PatternObject.groups]
    test ecx, ecx
    jz .groups_empty

    ; Create tuple of size = groups
    mov edi, ecx
    mov r14d, ecx              ; total groups
    call tuple_new
    mov r15, rax               ; r15 = the tuple

    ; Fill groups 1..groups
    mov ecx, 1                 ; start from group 1
.groups_loop:
    cmp ecx, r14d
    ja .groups_done
    mov [rbp - GS_I], rcx
    mov rdi, rbx
    mov rsi, rcx
    call sre_match_get_group_str    ; err: 1..groups, all in range
    ; If None and default was given, substitute default
    IS_NONE rax
    jne .groups_use_val
    ; Use default instead of None (borrowed ref, needs INCREF for tuple)
    mov rax, [rbp - GS_DEFAULT]
    INCREF_V rax, rdx
.groups_use_val:
    mov rcx, [rbp - GS_I]
    ; Inline tuple_set: tuple.ob_item[group-1] = rax (Value)
    ; Fresh strings from sre_match_get_group_str have refcount=1;
    ; tuple takes ownership without INCREF
    mov rdi, r15              ; tuple
    lea esi, [ecx - 1]        ; tuple index = group - 1
    movsx rsi, esi
    mov r8, [rdi + PyTupleObject.ob_item]
    mov [r8 + rsi * 8], rax
    inc ecx
    jmp .groups_loop

.groups_done:
    mov rax, r15               ; tuple
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.groups_empty:
    ; Return empty tuple
    xor edi, edi
    call tuple_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_match_groups_method

;; ============================================================================
;; sre_match_start_method(rdi = args, rsi = nargs) -> rax = int Value or 0
;; start(group=0)
;; ============================================================================
DEF_FUNC_LOCAL sre_match_start_method, 8            ; 1 pushes, so rsp is 16-aligned
    ; rdi = args (fat array), rsi = nargs
    push rbx
    mov rbx, [rdi]             ; self = args[0] payload
    lea rcx, [rdi + ARG1]         ; user args
    lea rdx, [rsi - 1]         ; user nargs

    ; Get group index (default 0)
    xor esi, esi               ; default group = 0
    test rdx, rdx
    jz .start_default
    mov rsi, [rcx]             ; group arg Value
    mov rdi, rbx
    call sre_match_resolve_group_idx
    ERR_M1 .start_fail
    ; rsi = resolved int index
.start_default:
.start_resolved:

    ; Get mark for group start
    shl rsi, 1                 ; mark_index = group * 2
    lea rax, [rbx + SRE_MatchObject.marks]

    ; Bounds check
    cmp rsi, [rbx + SRE_MatchObject.marks_count]
    jae .start_error

    mov rax, [rax + rsi*8]

    V_PACK_I64 rax, rdx
    pop rbx
    leave
    ret

.start_error:
    SET_EXC exc_IndexError_type, "no such group"
.start_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sre_match_start_method

;; ============================================================================
;; sre_match_end_method(rdi = args, rsi = nargs) -> rax = int Value or 0
;; end(group=0)
;; ============================================================================
DEF_FUNC_LOCAL sre_match_end_method, 8            ; 1 pushes, so rsp is 16-aligned
    ; rdi = args (fat array), rsi = nargs
    push rbx
    mov rbx, [rdi]             ; self = args[0] payload
    lea rcx, [rdi + ARG1]         ; user args
    lea rdx, [rsi - 1]         ; user nargs

    ; Get group index (default 0)
    xor esi, esi               ; default group = 0
    test rdx, rdx
    jz .end_default
    mov rsi, [rcx]             ; group arg Value
    mov rdi, rbx
    call sre_match_resolve_group_idx
    ERR_M1 .end_fail
    ; rsi = resolved int index
.end_default:
.end_resolved:

    shl rsi, 1
    inc rsi                     ; mark_index = group * 2 + 1
    lea rax, [rbx + SRE_MatchObject.marks]

    cmp rsi, [rbx + SRE_MatchObject.marks_count]
    jae .end_error

    mov rax, [rax + rsi*8]

    V_PACK_I64 rax, rdx
    pop rbx
    leave
    ret

.end_error:
    SET_EXC exc_IndexError_type, "no such group"
.end_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sre_match_end_method

;; ============================================================================
;; sre_match_span_method(self, args, nargs)
;; span(group=0) -> (start, end) tuple
;; ============================================================================
DEF_FUNC_LOCAL sre_match_span_method
    ; rdi = args (fat array), rsi = nargs
    push rbx
    push r12
    mov rbx, [rdi]             ; self = args[0] payload
    lea rcx, [rdi + 8]         ; user args
    lea rdx, [rsi - 1]         ; user nargs

    xor r12d, r12d             ; group = 0
    test rdx, rdx
    jz .span_default
    mov rsi, [rcx]             ; group arg Value
    mov rdi, rbx
    call sre_match_resolve_group_idx
    ERR_M1 .span_fail
    mov r12, rsi               ; resolved int index
.span_default:

    ; Get start and end
    mov rcx, r12
    shl rcx, 1
    lea rax, [rbx + SRE_MatchObject.marks]

    ; Bounds check
    lea rdx, [rcx + 1]
    cmp rdx, [rbx + SRE_MatchObject.marks_count]
    jae .span_error

    mov r8, [rax + rcx*8]      ; start
    mov r9, [rax + rcx*8 + 8]  ; end

    ; Save mark values across tuple_new call (clobbers caller-saved regs)
    push r8
    push r9

    ; Create tuple
    mov edi, 2
    call tuple_new

    pop r9
    pop r8

    mov r10, [rax + PyTupleObject.ob_item]
    V_PACK_I64 r8, r11
    mov [r10], r8
    V_PACK_I64 r9, r11
    mov [r10 + 8], r9

    pop r12
    pop rbx
    leave
    ret

.span_error:
    SET_EXC exc_IndexError_type, "no such group"
.span_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_match_span_method

;; ============================================================================
;; sre_match_groupdict_method(self, args, nargs)
;; groupdict(default=None) -> dict of named groups
;; ============================================================================
GD_SELF        equ 8
GD_RESULT      equ 16
GD_ENTRIES     equ 24
GD_IDX         equ 32
GD_CAP         equ 40
GD_DEFAULT     equ 48
GD_DEFAULT_TAG equ 56
GD_FRAME       equ 64            ; + 4 pushes = 96, 16-aligned

DEF_FUNC sre_match_groupdict_method, GD_FRAME
    ; rdi = args (fat array), rsi = nargs
    push rbx
    push r12
    push r13
    push r14

    mov rax, [rdi]             ; self = args[0] payload
    mov [rbp - GD_SELF], rax

    ; default arg (default = None)
    LOAD_NONE rcx
    lea rdx, [rsi - 1]        ; user nargs
    cmp rdx, 1
    jb .gd_no_default
    mov rcx, [rdi + 8]        ; default Value
.gd_no_default:
    mov [rbp - GD_DEFAULT], rcx

    ; Create result dict
    call dict_new
    mov [rbp - GD_RESULT], rax

    ; Get pattern's groupindex dict
    mov rax, [rbp - GD_SELF]
    mov rax, [rax + SRE_MatchObject.pattern]
    mov rcx, [rax + SRE_PatternObject.groupindex]
    test rcx, rcx
    jz .gd_done

    ; Iterate groupindex entries
    mov rax, [rcx + PyDictObject.entries]
    mov [rbp - GD_ENTRIES], rax
    mov rax, [rcx + PyDictObject.capacity]
    mov [rbp - GD_CAP], rax
    mov qword [rbp - GD_IDX], 0

.gd_loop:
    mov rax, [rbp - GD_IDX]
    cmp rax, [rbp - GD_CAP]
    jge .gd_done

    ; entry = entries + idx * DICT_ENTRY_SIZE
    mov rcx, [rbp - GD_ENTRIES]
    imul rax, DICT_ENTRY_SIZE
    lea r12, [rcx + rax]       ; r12 = entry ptr

    ; Skip empty and tombstoned entries
    ENTRY_CLASSIFY r12, .gd_next, .gd_next

    mov r13, [r12 + DictEntry.key]       ; name Value

    ; group_idx = entry->value, an integer Value (immediate or boxed)
    mov rdi, [r12 + DictEntry.value]
    call val_to_i64
    mov rsi, rax

    ; sre_match_get_group_str(self, group_idx)
    mov rdi, [rbp - GD_SELF]
    call sre_match_get_group_str    ; err: groupindex names only real groups
    ; rax = val Value
    ; If None, substitute default.
    ;
    ; sre_match_get_group_str hands back a fresh string the dict_set below
    ; adopts, and the DECREF_V after it releases this frame's reference.  The
    ; default is BORROWED from the caller's argument array, so it has to be
    ; INCREFed here or that DECREF_V takes the caller's reference instead:
    ; `d = m.groupdict('N/A')` left the dict holding a co_consts string it did
    ; not own, and the interpreter read freed memory at shutdown, when whichever
    ; of the two died first took the string with it.  groups() has always done
    ; this; groupdict() did not.
    IS_NONE rax
    jne .gd_use_val
    mov rax, [rbp - GD_DEFAULT]
    INCREF_V rax, rdx
.gd_use_val:

    ; dict_set(result, name Value, val Value)
    push rax
    sub rsp, 8
    mov rdi, [rbp - GD_RESULT]
    mov rsi, r13               ; key Value
    mov rdx, rax               ; val Value
    call dict_set
    ERR_M1 .gd_set_raised
    add rsp, 8
    pop rax
    DECREF_V rax, rdx

.gd_next:
    inc qword [rbp - GD_IDX]
    jmp .gd_loop

.gd_done:
    mov rax, [rbp - GD_RESULT]

    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.gd_set_raised:
    add rsp, 8
    pop rax
    DECREF_V rax, rdx           ; the group's value
    mov rdi, [rbp - GD_RESULT]
    call obj_decref
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_match_groupdict_method

;; ============================================================================
;; sre_match_expand_method(rdi = args, rsi = nargs) -> rax = str/bytes Value or 0
;; expand(template) -- the template mini-language, in src/pyo/sre_template.asm.
;; ============================================================================
EX_SELF   equ 8
EX_TMPL   equ 16
EX_FRAME  equ 32            ; + 0 pushes = 32

DEF_FUNC_LOCAL sre_match_expand_method, EX_FRAME
    ; rdi = args (fat array), rsi = nargs
    cmp rsi, 2
    jne .ex_args
    mov rax, [rdi]
    mov [rbp - EX_SELF], rax
    mov rax, [rdi + ARG1]
    mov [rbp - EX_TMPL], rax

    V_TEST_PTR rax, rcx
    ja .ex_type
    ; A str SUBCLASS is a str.  An exact-type compare here refused
    ; m.expand(S(template)) for `class S(str)`, where CPython expands it and
    ; hands back a plain str -- and a template is exactly the sort of thing a
    ; program keeps in a str subclass of its own.
    ; And a bytes template for a bytes pattern: the two kinds must agree, as
    ; they do everywhere else in the engine.
    mov rcx, [rax + PyObject.ob_type]
    mov rdx, [rbp - EX_SELF]
    mov rdx, [rdx + SRE_MatchObject.pattern]
    cmp qword [rdx + SRE_PatternObject.is_bytes], 0
    jne .ex_want_bytes
    REQUIRE_STR_TYPE rcx, rdx, .ex_type
    jmp .ex_kind_ok
.ex_want_bytes:
    extern bytes_type
    IS_TYPE rcx, bytes_type
    je .ex_kind_ok
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jz .ex_type
.ex_kind_ok:

    mov rdi, rax
    mov rax, [rbp - EX_SELF]
    mov rsi, [rax + SRE_MatchObject.pattern]
    extern sre_template_parse
    call sre_template_parse
    ERR_NULL .ex_fail
    mov [rbp - EX_TMPL], rax

    mov rdi, rax
    mov rsi, [rbp - EX_SELF]
    extern sre_template_expand
    call sre_template_expand    ; err: its 0 is returned, once the template is released
    mov [rbp - EX_SELF], rax
    mov rdi, [rbp - EX_TMPL]
    call obj_decref
    mov rax, [rbp - EX_SELF]
    leave
    ret

.ex_type:
    FAIL exc_TypeError_type, "expected str instance", .ex_fail
.ex_args:
    SET_EXC exc_TypeError_type, "expand() takes exactly one argument"
.ex_fail:
    xor eax, eax
    leave
    ret
END_FUNC sre_match_expand_method

;; ============================================================================
;; sre_match_copy_method(rdi = args, rsi = nargs) -> rax = self Value (INCREF'd)
;; __copy__ / __deepcopy__ — match objects are effectively immutable.
;; Returns self (INCREF'd).
;; ============================================================================
DEF_FUNC sre_match_copy_method
    ; rdi = args (fat array), rsi = nargs
    mov rax, [rdi]             ; self payload
    INCREF rax
    leave
    ret
END_FUNC sre_match_copy_method

;; ============================================================================
;; sre_match_subscript(self, key, key_tag) -> (rax, edx)
;; __getitem__ for match[group] indexing.
;; ============================================================================
DEF_FUNC_LOCAL sre_match_subscript, 8            ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call sre_match_resolve_group_idx
    ERR_M1 .ms_fail
    mov rdi, rbx               ; self
    ; rsi already = resolved group index
    call sre_match_get_group_str    ; err: its 0 is this slot's own
    pop rbx
    leave
    ret
.ms_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sre_match_subscript

;; ============================================================================
;; sre_match_method_getitem(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC sre_match_method_getitem
    REQUIRE_SELF sre_match_type, "__getitem__"
    cmp rsi, 2
    jne .mmg_bad
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call sre_match_subscript    ; err: 0 propagated directly
    leave
    ret
.mmg_bad:
    SET_EXC exc_TypeError_type, "expected exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC sre_match_method_getitem

;; ============================================================================
;; sre_match_getattr(PyObject* self, PyObject* name) -> rax = Value
;; ============================================================================
MGA_FUNC  equ 8             ; the builtin wrapper, released once bound
MGA_BOUND equ 16            ; the bound method
MGA_N     equ 24            ; regs: number of groups + 1
MGA_OUTER equ 32            ; regs: the outer tuple
MGA_I     equ 40            ; regs: the group being filled
MGA_FRAME equ 48            ; + 2 pushes = 64, 16-aligned
DEF_FUNC sre_match_getattr, MGA_FRAME
    push rbx
    push r12

    mov rbx, rdi               ; self
    mov r12, rsi               ; name

    lea rdi, [r12 + PyStrObject.data]

    ; Check methods
    lea rsi, [rel sm_group_str]
    call sre_strcmp
    test eax, eax
    jz .mga_group

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_groups_str]
    call sre_strcmp
    test eax, eax
    jz .mga_groups

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_groupdict_str]
    call sre_strcmp
    test eax, eax
    jz .mga_groupdict

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_start_str]
    call sre_strcmp
    test eax, eax
    jz .mga_start

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_end_str]
    call sre_strcmp
    test eax, eax
    jz .mga_end

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_span_str]
    call sre_strcmp
    test eax, eax
    jz .mga_span

    ; Check attributes
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_re_str]
    call sre_strcmp
    test eax, eax
    jz .mga_re

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_string_str]
    call sre_strcmp
    test eax, eax
    jz .mga_string

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_pos_str]
    call sre_strcmp
    test eax, eax
    jz .mga_pos

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_endpos_str]
    call sre_strcmp
    test eax, eax
    jz .mga_endpos

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_lastindex_str]
    call sre_strcmp
    test eax, eax
    jz .mga_lastindex

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_lastgroup_str]
    call sre_strcmp
    test eax, eax
    jz .mga_lastgroup

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_regs_str]
    call sre_strcmp
    test eax, eax
    jz .mga_regs

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_expand_str]
    call sre_strcmp
    test eax, eax
    jz .mga_expand

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_copy_str]
    call sre_strcmp
    test eax, eax
    jz .mga_copy

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel sm_deepcopy_str]
    call sre_strcmp
    test eax, eax
    jz .mga_copy

    ; Not found
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

    ; --- Methods (create bound methods) ---
.mga_group:
    lea rdi, [rel sre_match_group_method]
    lea rsi, [rel sm_group_str]
    jmp .mga_bind
.mga_groups:
    lea rdi, [rel sre_match_groups_method]
    lea rsi, [rel sm_groups_str]
    jmp .mga_bind
.mga_groupdict:
    lea rdi, [rel sre_match_groupdict_method]
    lea rsi, [rel sm_groupdict_str]
    jmp .mga_bind
.mga_start:
    lea rdi, [rel sre_match_start_method]
    lea rsi, [rel sm_start_str]
    jmp .mga_bind
.mga_end:
    lea rdi, [rel sre_match_end_method]
    lea rsi, [rel sm_end_str]
    jmp .mga_bind
.mga_span:
    lea rdi, [rel sre_match_span_method]
    lea rsi, [rel sm_span_str]

.mga_bind:
    call builtin_func_new      ; rax = builtin func wrapper
    mov rsi, rbx               ; rsi = self (match object)
    mov rdi, rax               ; rdi = func
    mov [rbp - MGA_FUNC], rax  ; save for DECREF
    call method_new            ; rax = bound method
    mov [rbp - MGA_BOUND], rax
    mov rdi, [rbp - MGA_FUNC]  ; DECREF builtin func (method_new INCREF'd)
    call obj_decref
    mov rax, [rbp - MGA_BOUND]
    pop r12
    pop rbx
    leave
    ret

    ; --- Attributes ---
.mga_re:
    mov rax, [rbx + SRE_MatchObject.pattern]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.mga_string:
    mov rax, [rbx + SRE_MatchObject.string]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.mga_pos:
    mov rax, [rbx + SRE_MatchObject.pos]
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.mga_endpos:
    mov rax, [rbx + SRE_MatchObject.endpos]
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.mga_lastindex:
    mov rax, [rbx + SRE_MatchObject.lastindex]
    cmp rax, -1
    je .mga_lastindex_none
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret
.mga_lastindex_none:
    xor eax, eax
    RET_NONE
    pop r12
    pop rbx
    leave
    ret

.mga_lastgroup:
    mov rax, [rbx + SRE_MatchObject.lastgroup]
    test rax, rax
    jz .mga_lastgroup_none
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.mga_lastgroup_none:
    xor eax, eax
    RET_NONE
    pop r12
    pop rbx
    leave
    ret

.mga_regs:
    ; Build tuple of (start, end) tuples for all groups
    mov rax, [rbx + SRE_MatchObject.pattern]
    mov ecx, [rax + SRE_PatternObject.groups]
    inc ecx                    ; ngroups = groups + 1
    movsx rcx, ecx
    mov [rbp - MGA_N], rcx

    ; Create outer tuple
    mov edi, ecx
    call tuple_new
    mov [rbp - MGA_OUTER], rax

    mov qword [rbp - MGA_I], 0
.mga_regs_loop:
    mov rcx, [rbp - MGA_I]
    cmp rcx, [rbp - MGA_N]
    jge .mga_regs_done

    ; Create inner tuple (2 elements)
    mov edi, 2
    call tuple_new
    ; rax = inner tuple

    ; Get start/end marks for group i
    mov rcx, [rbp - MGA_I]
    shl rcx, 1                 ; mark_index = i * 2
    lea r10, [rbx + SRE_MatchObject.marks]
    mov rdx, [r10 + rcx*8]     ; start
    mov rcx, [r10 + rcx*8 + 8] ; end

    mov r8, [rax + PyTupleObject.ob_item]
    ; inner[0] = start, inner[1] = end
    V_PACK_I64 rdx, r9
    mov [r8], rdx
    V_PACK_I64 rcx, r9
    mov [r8 + 8], rcx

    ; Set outer[i] = inner (heap ptr)
    mov r10, [rbp - MGA_OUTER]
    mov r10, [r10 + PyTupleObject.ob_item]       ; payloads
    mov rcx, [rbp - MGA_I]
    mov [r10 + rcx * 8], rax

    inc qword [rbp - MGA_I]
    jmp .mga_regs_loop

.mga_regs_done:
    mov rax, [rbp - MGA_OUTER]
    pop r12
    pop rbx
    leave
    ret

.mga_expand:
    lea rdi, [rel sre_match_expand_method]
    lea rsi, [rel sm_expand_str]
    jmp .mga_bind

.mga_copy:
    lea rdi, [rel sre_match_copy_method]
    lea rsi, [rel sm_copy_str]
    jmp .mga_bind
END_FUNC sre_match_getattr

; sre_strcmp is now shared from sre_pattern.asm (extern sre_strcmp)

;; ============================================================================
;; Type definition
;; ============================================================================
section .data
align 8

sre_match_mapping_methods:
    dq 0                       ; mp_length
    dq sre_match_subscript     ; mp_subscript
    dq 0                       ; mp_ass_subscript

align 8
sre_match_number_methods:
    dq 0                       ; nb_add
    dq 0                       ; nb_subtract
    dq 0                       ; nb_multiply
    dq 0                       ; nb_remainder
    dq 0                       ; nb_divmod
    dq 0                       ; nb_power
    dq 0                       ; nb_negative
    dq 0                       ; nb_positive
    dq 0                       ; nb_absolute
    dq sre_match_bool          ; nb_bool
    dq 0                       ; nb_invert
    dq 0                       ; nb_lshift
    dq 0                       ; nb_rshift
    dq 0                       ; nb_and
    dq 0                       ; nb_xor
    dq 0                       ; nb_or
    dq 0                       ; nb_int
    dq 0                       ; nb_float
    dq 0                       ; nb_floor_divide
    dq 0                       ; nb_true_divide
    dq 0                       ; nb_index
    dq 0                       ; nb_iadd
    dq 0                       ; nb_isub
    dq 0                       ; nb_imul
    dq 0                       ; nb_irem
    dq 0                       ; nb_ipow
    dq 0                       ; nb_ilshift
    dq 0                       ; nb_irshift
    dq 0                       ; nb_iand
    dq 0                       ; nb_ixor
    dq 0                       ; nb_ior
    dq 0                       ; nb_ifloor_divide
    dq 0                       ; nb_itrue_divide
    dq 0 ; nb_matmul
    dq 0 ; nb_imatmul

align 8
global sre_match_type
sre_match_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type               ; ob_type
    dq sm_type_name            ; tp_name
    dq SRE_MatchObject_size    ; tp_basicsize
    dq sre_match_dealloc       ; tp_dealloc
    dq sre_match_repr          ; tp_repr
    dq sre_match_repr          ; tp_str
    dq 0                       ; tp_hash
    dq 0                       ; tp_call
    dq sre_match_getattr       ; tp_getattr
    dq 0                       ; tp_setattr
    dq 0                       ; tp_richcompare
    dq 0                       ; tp_iter
    dq 0                       ; tp_iternext
    dq 0                       ; tp_init
    dq 0                       ; tp_new
    dq sre_match_number_methods ; tp_as_number
    dq 0                       ; tp_as_sequence
    dq sre_match_mapping_methods ; tp_as_mapping
    dq 0                       ; tp_base
    dq 0                       ; tp_dict
    dq 0                       ; tp_mro
    dq TYPE_FLAG_FINAL         ; tp_flags
    dq 0                       ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
sm_type_name:      db "re.Match", 0
sm_group_str:      db "group", 0
sm_groups_str:     db "groups", 0
sm_groupdict_str:  db "groupdict", 0
sm_start_str:      db "start", 0
sm_end_str:        db "end", 0
sm_span_str:       db "span", 0
sm_re_str:         db "re", 0
sm_string_str:     db "string", 0
sm_pos_str:        db "pos", 0
sm_endpos_str:     db "endpos", 0
sm_lastindex_str:  db "lastindex", 0
sm_lastgroup_str:  db "lastgroup", 0
sm_regs_str:       db "regs", 0
sm_expand_str:     db "expand", 0
sm_copy_str:       db "__copy__", 0
sm_deepcopy_str:   db "__deepcopy__", 0
