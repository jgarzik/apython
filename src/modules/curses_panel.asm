; curses_panel.asm - native `_curses_panel` module over libpanelw.
;
; Implements CPython 3.12's `_curses_panel` extension:
;   - `_curses_panel.error` (subclass of Exception)
;   - `_curses_panel.version` = b"2.1"
;   - `_curses_panel.panel` type (GC-tracked; holds window + arbitrary userptr)
;   - `new_panel(win)`, `top_panel()`, `bottom_panel()`, `update_panels()`
;   - Panel methods: `above`, `below`, `bottom`, `top`, `hidden`, `hide`,
;     `show`, `move`, `replace`, `set_userptr`, `userptr`, `window`

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"

ASM_INIT

CF_S8 equ 8
CF_S16 equ 16
CF_S24 equ 24
CF_S32 equ 32
CF_S40 equ 40
CF_S48 equ 48
CF_S56 equ 56
CF_S64 equ 64

; --- runtime / objects ---
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern bytes_from_data
extern dict_new
extern dict_set_str
extern exc_TypeError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern module_new
extern none_singleton
extern obj_decref
extern set_exception
extern str_from_cstr_heap
extern type_stamp_methods
extern type_type

; --- curses.asm / curses_win.asm ---
extern curses_int_arg
extern curses_make_error_type
extern curses_win_type

; --- libpanelw ---
extern bottom_panel
extern del_panel
extern hide_panel
extern move_panel
extern new_panel
extern panel_above
extern panel_below
extern panel_hidden
extern replace_panel
extern show_panel
extern top_panel
extern update_panels

CURSES_WIN_PTR equ PyObject_size        ; +24: WINDOW*

; PyCursesPanelObject layout (GC-tracked)
PAN_PTR     equ PyObject_size           ; +24: PANEL*
PAN_WIN     equ PyObject_size + 8       ; +32: PyCursesWindowObject* (owned)
PAN_USERPTR equ PyObject_size + 16      ; +40: Value userptr (owned, 0 = unset)
PAN_NEXT    equ PyObject_size + 24      ; +48: live panel list next
PAN_PREV    equ PyObject_size + 32      ; +56: live panel list prev
PAN_SIZE    equ PyObject_size + 40      ; 64 bytes

ERR_VAL     equ -1

section .bss
alignb 8
cp_error_type: resq 1
cp_list_head:  resq 1
alignb 4
cp_inited:     resd 1

section .text

;; ============================================================================
;; cp_raise_err(rdi = msg cstr) -> rax = 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL cp_raise_err, 0
    mov rsi, rdi
    mov rdi, [rel cp_error_type]
    call set_exception
    xor eax, eax
    leave
    ret
END_FUNC cp_raise_err

;; ============================================================================
;; cp_check_err(edi = rc) -> None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL cp_check_err, 0
    cmp edi, ERR_VAL
    je .err
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.err:
    CSTRING rdi, "curses panel function returned ERR"
    call cp_raise_err                   ; err: returns 0
    leave
    ret
END_FUNC cp_check_err

;; ============================================================================
;; cp_find_panel(rdi = PANEL*) -> PyCursesPanelObject* (INCREF'd) or None
;; Maps a live PANEL* to its Python wrapper via the live panel list.
;; ============================================================================
DEF_FUNC_LOCAL cp_find_panel, 0
    test rdi, rdi
    jz .ret_none
    mov rax, [rel cp_list_head]
.loop:
    test rax, rax
    jz .ret_none
    cmp [rax + PAN_PTR], rdi
    je .found
    mov rax, [rax + PAN_NEXT]
    jmp .loop
.found:
    INCREF rax
    leave
    ret
.ret_none:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
END_FUNC cp_find_panel

;; ============================================================================
;; cp_unlink(rdi = PyCursesPanelObject*) -> void
;; Removes panel from the live panel doubly-linked list.
;; ============================================================================
DEF_FUNC_BARE cp_unlink
    mov rax, [rdi + PAN_PREV]
    mov rcx, [rdi + PAN_NEXT]
    test rax, rax
    jz .was_head
    mov [rax + PAN_NEXT], rcx
    jmp .upd_next
.was_head:
    cmp [rel cp_list_head], rdi
    jne .upd_next
    mov [rel cp_list_head], rcx
.upd_next:
    test rcx, rcx
    jz .clear_links
    mov [rcx + PAN_PREV], rax
.clear_links:
    mov qword [rdi + PAN_PREV], 0
    mov qword [rdi + PAN_NEXT], 0
    ret
END_FUNC cp_unlink

;; ============================================================================
;; cp_dealloc(rdi = PyCursesPanelObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL cp_dealloc, 8
    push rbx
    mov rbx, rdi
    call cp_unlink
    mov rdi, [rbx + PAN_PTR]
    test rdi, rdi
    jz .no_pan
    mov qword [rbx + PAN_PTR], 0
    call del_panel wrt ..plt
.no_pan:
    mov rax, [rbx + PAN_USERPTR]
    test rax, rax
    jz .no_uptr
    mov qword [rbx + PAN_USERPTR], 0
    DECREF_V rax, rcx
.no_uptr:
    mov rdi, [rbx + PAN_WIN]
    test rdi, rdi
    jz .no_win
    mov qword [rbx + PAN_WIN], 0
    call obj_decref
.no_win:
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC cp_dealloc

;; ============================================================================
;; cp_traverse(rdi = panel, r14 = visit callback) -> void
;; ============================================================================
DEF_FUNC_LOCAL cp_traverse, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PAN_WIN]
    VISIT_PTR rdi
    mov rdi, [rbx + PAN_USERPTR]
    VISIT_V rdi, rsi
    pop rbx
    leave
    ret
END_FUNC cp_traverse

;; ============================================================================
;; cp_clear(rdi = panel) -> int
;; Only clears PAN_USERPTR (window is non-GC and must outlive PANEL* until
;; cp_dealloc calls del_panel).
;; ============================================================================
DEF_FUNC_LOCAL cp_clear, 8
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PAN_USERPTR]
    test rax, rax
    jz .done
    mov qword [rbx + PAN_USERPTR], 0
    DECREF_V rax, rcx
.done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cp_clear

;; ============================================================================
;; Module functions
;; ============================================================================

;; cp_new_panel(rdi = args, rsi = nargs) -> panel or 0
DEF_FUNC_LOCAL cp_new_panel, 24         ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "new_panel() takes no keyword arguments", .fail
    mov rbx, [rdi]
    V_TEST_PTR rbx, rax
    ja .bad_win
    test rbx, rbx
    jz .bad_win
    lea rax, [rel curses_win_type]
    cmp [rbx + PyObject.ob_type], rax
    jne .bad_win

    mov rdi, [rbx + CURSES_WIN_PTR]
    call new_panel wrt ..plt
    test rax, rax
    jz .pan_err
    mov [rbp - CF_S8], rax

    mov edi, PAN_SIZE
    lea rsi, [rel curses_panel_type]
    call gc_alloc
    test rax, rax
    jz .free_pan
    mov rcx, [rbp - CF_S8]
    mov [rax + PAN_PTR], rcx
    mov [rax + PAN_WIN], rbx
    INCREF rbx
    mov qword [rax + PAN_USERPTR], 0
    ; Insert at head of live panel list
    mov rdx, [rel cp_list_head]
    mov [rax + PAN_NEXT], rdx
    mov qword [rax + PAN_PREV], 0
    test rdx, rdx
    jz .set_head
    mov [rdx + PAN_PREV], rax
.set_head:
    mov [rel cp_list_head], rax
    mov rbx, rax
    mov rdi, rax
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
.free_pan:
    mov rdi, [rbp - CF_S8]
    call del_panel wrt ..plt
    jmp .fail
.pan_err:
    CSTRING rdi, "new_panel() returned NULL"
    call cp_raise_err                   ; err: returns 0
    jmp .fail
.bad_win:
    FAIL exc_TypeError_type, "new_panel() argument must be a curses window", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cp_new_panel

;; cp_top_panel(rdi = args, rsi = nargs) -> panel or None
DEF_FUNC_LOCAL cp_top_panel, 0
    NO_KEYWORDS_RET "top_panel() takes no keyword arguments", .fail
    xor edi, edi
    call panel_below wrt ..plt
    mov rdi, rax
    call cp_find_panel
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cp_top_panel

;; cp_bottom_panel(rdi = args, rsi = nargs) -> panel or None
DEF_FUNC_LOCAL cp_bottom_panel, 0
    NO_KEYWORDS_RET "bottom_panel() takes no keyword arguments", .fail
    xor edi, edi
    call panel_above wrt ..plt
    mov rdi, rax
    call cp_find_panel
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cp_bottom_panel

;; cp_update_panels(rdi = args, rsi = nargs) -> None
DEF_FUNC_LOCAL cp_update_panels, 0
    NO_KEYWORDS_RET "update_panels() takes no keyword arguments", .fail
    call update_panels wrt ..plt
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cp_update_panels

;; ============================================================================
;; Panel methods
;; ============================================================================

;; cpm_above(rdi = args, rsi = nargs) -> panel or None
DEF_FUNC_LOCAL cpm_above, 0
    NO_KEYWORDS_RET "above() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + PAN_PTR]
    call panel_above wrt ..plt
    mov rdi, rax
    call cp_find_panel
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_above

;; cpm_below(rdi = args, rsi = nargs) -> panel or None
DEF_FUNC_LOCAL cpm_below, 0
    NO_KEYWORDS_RET "below() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + PAN_PTR]
    call panel_below wrt ..plt
    mov rdi, rax
    call cp_find_panel
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_below

;; cpm_bottom(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cpm_bottom, 0
    NO_KEYWORDS_RET "bottom() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + PAN_PTR]
    call bottom_panel wrt ..plt
    mov edi, eax
    call cp_check_err                   ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_bottom

;; cpm_top(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cpm_top, 0
    NO_KEYWORDS_RET "top() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + PAN_PTR]
    call top_panel wrt ..plt
    mov edi, eax
    call cp_check_err                   ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_top

;; cpm_hide(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cpm_hide, 0
    NO_KEYWORDS_RET "hide() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + PAN_PTR]
    call hide_panel wrt ..plt
    mov edi, eax
    call cp_check_err                   ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_hide

;; cpm_show(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cpm_show, 0
    NO_KEYWORDS_RET "show() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + PAN_PTR]
    call show_panel wrt ..plt
    mov edi, eax
    call cp_check_err                   ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_show

;; cpm_hidden(rdi = args, rsi = nargs) -> bool
DEF_FUNC_LOCAL cpm_hidden, 0
    NO_KEYWORDS_RET "hidden() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + PAN_PTR]
    call panel_hidden wrt ..plt
    test eax, eax
    jz .f
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.f:
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_hidden

;; cpm_move(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cpm_move, 24             ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "move() takes no keyword arguments", .fail
    mov rbx, rdi
    mov rdi, [rbx + 8]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + 16]
    call curses_int_arg
    ERR_M1 .fail
    mov edx, eax
    mov esi, dword [rbp - CF_S8]
    mov rax, [rbx]
    mov rdi, [rax + PAN_PTR]
    call move_panel wrt ..plt
    mov edi, eax
    call cp_check_err                   ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cpm_move

;; cpm_replace(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cpm_replace, 24          ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "replace() takes no keyword arguments", .fail
    mov rbx, rdi
    mov rax, [rbx + 8]
    V_TEST_PTR rax, rcx
    ja .bad_win
    test rax, rax
    jz .bad_win
    lea rcx, [rel curses_win_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .bad_win
    mov rcx, [rbx]
    mov rdi, [rcx + PAN_PTR]
    mov rsi, [rax + CURSES_WIN_PTR]
    call replace_panel wrt ..plt
    cmp eax, ERR_VAL
    je .err
    ; Swap PAN_WIN safely before decref
    mov rcx, [rbx]
    mov rdx, [rbx + 8]
    INCREF rdx
    mov rdi, [rcx + PAN_WIN]
    mov [rcx + PAN_WIN], rdx
    test rdi, rdi
    jz .ok
    call obj_decref
.ok:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.err:
    CSTRING rdi, "replace_panel() returned ERR"
    call cp_raise_err                   ; err: returns 0
    jmp .fail
.bad_win:
    FAIL exc_TypeError_type, "replace() argument must be a curses window", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cpm_replace

;; cpm_set_userptr(rdi = args, rsi = nargs) -> None
;; Swaps PAN_USERPTR before releasing old reference (reentrant __del__ safe).
DEF_FUNC_LOCAL cpm_set_userptr, 8
    push rbx
    NO_KEYWORDS_RET "set_userptr() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rax, [rdi + 8]
    INCREF_V rax, rcx
    mov rdx, [rbx + PAN_USERPTR]
    mov [rbx + PAN_USERPTR], rax
    test rdx, rdx
    jz .done
    DECREF_V rdx, rcx
.done:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cpm_set_userptr

;; cpm_userptr(rdi = args, rsi = nargs) -> Value or 0
DEF_FUNC_LOCAL cpm_userptr, 0
    NO_KEYWORDS_RET "userptr() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov rax, [rcx + PAN_USERPTR]
    test rax, rax
    jz .not_set
    INCREF_V rax, rdx
    leave
    ret
.not_set:
    CSTRING rdi, "no userptr set"
    call cp_raise_err                   ; err: returns 0
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_userptr

;; cpm_window(rdi = args, rsi = nargs) -> window
DEF_FUNC_LOCAL cpm_window, 0
    NO_KEYWORDS_RET "window() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov rax, [rcx + PAN_WIN]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cpm_window

;; ============================================================================
;; curses_panel_module_create() -> PyModuleObject* or 0
;; ============================================================================
CPM_KEY   equ 8
CPM_VAL   equ 16
CPM_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global curses_panel_module_create
DEF_FUNC curses_panel_module_create, CPM_FRAME
    push rbx
    push r12

    cmp dword [rel cp_inited], 0
    jne .type_ready
    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax
    lea rbx, [rel cp_method_table]
.m_loop:
    mov rsi, [rbx]
    test rsi, rsi
    jz .m_done
    mov rdi, [rbx + 8]
    mov edx, dword [rbx + 16]
    mov ecx, dword [rbx + 24]
    call builtin_func_new_checked
    mov [rbp - CPM_VAL], rax
    mov rdi, [rbx]
    call str_from_cstr_heap
    mov [rbp - CPM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CPM_VAL]
    call dict_set_str
    mov rdi, [rbp - CPM_KEY]
    call obj_decref
    mov rdi, [rbp - CPM_VAL]
    call obj_decref
    add rbx, 32
    jmp .m_loop
.m_done:
    lea rax, [rel curses_panel_type]
    mov [rax + PyTypeObject.tp_dict], r12
    mov rdi, rax
    call type_stamp_methods
    mov dword [rel cp_inited], 1
.type_ready:

    CSTRING rdi, "_curses_panel"
    call curses_make_error_type
    test rax, rax
    jz .fail
    mov [rel cp_error_type], rax
    INCREF rax

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; error
    CSTRING rdi, "error"
    call str_from_cstr_heap
    mov [rbp - CPM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rel cp_error_type]
    call dict_set_str
    mov rdi, [rbp - CPM_KEY]
    call obj_decref
    mov rdi, [rel cp_error_type]
    call obj_decref

    ; panel type
    CSTRING rdi, "panel"
    call str_from_cstr_heap
    mov [rbp - CPM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel curses_panel_type]
    call dict_set_str
    mov rdi, [rbp - CPM_KEY]
    call obj_decref

    ; version = b"2.1"
    CSTRING rdi, "2.1"
    mov esi, 3
    call bytes_from_data
    mov [rbp - CPM_VAL], rax
    CSTRING rdi, "version"
    call str_from_cstr_heap
    mov [rbp - CPM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CPM_VAL]
    call dict_set_str
    mov rdi, [rbp - CPM_KEY]
    call obj_decref
    mov rdi, [rbp - CPM_VAL]
    call obj_decref

    ; Module functions
    lea rbx, [rel cp_func_table]
.f_loop:
    mov rsi, [rbx]
    test rsi, rsi
    jz .f_done
    mov rdi, [rbx + 8]
    mov edx, dword [rbx + 16]
    mov ecx, dword [rbx + 24]
    call builtin_func_new_checked
    mov [rbp - CPM_VAL], rax
    mov rdi, [rbx]
    call str_from_cstr_heap
    mov [rbp - CPM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CPM_VAL]
    call dict_set_str
    mov rdi, [rbp - CPM_KEY]
    call obj_decref
    mov rdi, [rbp - CPM_VAL]
    call obj_decref
    add rbx, 32
    jmp .f_loop
.f_done:

    CSTRING rdi, "_curses_panel"
    call str_from_cstr_heap
    mov [rbp - CPM_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - CPM_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC curses_panel_module_create

%macro CP_FN 4
    %defstr %%s %1
    [section .rodata.cpnames]
    %%n: db %%s, 0
    __?SECT?__
    dq %%n, %2, %3, %4
%endmacro

section .rodata
cp_tname: db "_curses_panel.panel", 0

align 8
cp_func_table:
    CP_FN new_panel,     cp_new_panel,     1, 1
    CP_FN top_panel,     cp_top_panel,     0, 0
    CP_FN bottom_panel,  cp_bottom_panel,  0, 0
    CP_FN update_panels, cp_update_panels, 0, 0
    dq 0, 0, 0, 0

align 8
cp_method_table:
    CP_FN above,       cpm_above,       1, 1
    CP_FN below,       cpm_below,       1, 1
    CP_FN bottom,      cpm_bottom,      1, 1
    CP_FN top,         cpm_top,         1, 1
    CP_FN hide,        cpm_hide,        1, 1
    CP_FN show,        cpm_show,        1, 1
    CP_FN hidden,      cpm_hidden,      1, 1
    CP_FN move,        cpm_move,        3, 3
    CP_FN replace,     cpm_replace,     2, 2
    CP_FN set_userptr, cpm_set_userptr, 2, 2
    CP_FN userptr,     cpm_userptr,     1, 1
    CP_FN window,      cpm_window,      1, 1
    dq 0, 0, 0, 0

section .data
align 8
global curses_panel_type
curses_panel_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0, ob_mutex=0
    dq type_type                        ; ob_type
    dq cp_tname                         ; tp_name
    dq PAN_SIZE                         ; tp_basicsize
    dq cp_dealloc                       ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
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
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                                ; tp_bases
    dq cp_traverse                      ; tp_traverse
    dq cp_clear                         ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
