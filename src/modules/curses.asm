; curses.asm - native `_curses` module over libncursesw.
;
; Implements CPython 3.12's `_curses` extension (module-level functions,
; constants, `error`, `ncurses_version` structseq, and shared helpers for
; `curses_win.asm` and `curses_panel.asm`).

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"


CF_S8 equ 8
CF_S16 equ 16
CF_S24 equ 24
CF_S32 equ 32
CF_S40 equ 40
CF_S48 equ 48
CF_S56 equ 56
CF_S64 equ 64

; --- runtime / objects ---
extern ap_strlen
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern bytes_from_data
extern bytes_type
extern dict_new
extern dict_set_str
extern exc_Exception_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern fclose
extern int_fits_i64
extern int_is_integer
extern math_bind_kw_named
extern module_new
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern set_exception
extern str_from_cstr_heap
extern str_type
extern structseq_dealloc
extern structseq_getattr
extern structseq_init_type
extern structseq_new
extern structseq_repr
extern structseq_set
extern sys_modules_dict
extern tuple_new
extern type_from_parts
extern type_type

; --- curses_win.asm ---
extern curses_win_type
extern curses_win_init_type
extern curses_win_new

; --- libncursesw / libtinfo ---
extern LINES
extern COLS
extern COLORS
extern COLOR_PAIRS
extern ESCDELAY
extern TABSIZE
extern stdscr
extern curscr
extern acs_map

extern baudrate
extern beep
extern can_change_color
extern cbreak
extern color_content
extern curs_set
extern curses_version
extern def_prog_mode
extern def_shell_mode
extern delay_output
extern doupdate
extern echo
extern endwin
extern erasechar
extern extended_color_content
extern extended_pair_content
extern filter
extern flash
extern flushinp
extern getmouse
extern getwin
extern halfdelay
extern has_colors
extern has_ic
extern has_il
extern has_key
extern init_color
extern init_extended_color
extern init_extended_pair
extern init_pair
extern initscr
extern intrflush
extern is_term_resized
extern isendwin
extern keyname
extern killchar
extern longname
extern meta
extern mouseinterval
extern mousemask
extern napms
extern newpad
extern newwin
extern nl
extern nocbreak
extern noecho
extern nonl
extern noqiflush
extern noraw
extern pair_content
extern putp
extern qiflush
extern raw
extern reset_prog_mode
extern reset_shell_mode
extern resetty
extern resize_term
extern resizeterm
extern savetty
extern set_escdelay
extern set_tabsize
extern setupterm
extern start_color
extern termattrs
extern termname
extern tigetflag
extern tigetnum
extern tigetstr
extern tparm
extern typeahead
extern unctrl
extern unget_wch
extern ungetch
extern ungetmouse
extern use_default_colors
extern use_env
extern COLOR_PAIR
extern PAIR_NUMBER
extern getcury
extern getcurx

; Window object layout (shared with curses_win.asm & curses_panel.asm)
CURSES_WIN_PTR equ PyObject_size        ; +24: WINDOW*
CURSES_WIN_ENC equ PyObject_size + 8    ; +32: PyStrObject* encoding
CURSES_WIN_STD equ PyObject_size + 16   ; +40: qword 1 if stdscr (don't delwin)
CURSES_WIN_SZ  equ PyObject_size + 24   ; 48 bytes

ERR_VAL        equ -1
OK_VAL         equ 0
KEY_MIN_VAL    equ 257
KEY_MAX_VAL    equ 511

section .bss
alignb 8
global curses_error_type
curses_error_type:          resq 1
global curses_mod_dict
curses_mod_dict:            resq 1
global curses_initialised
curses_initialised:         resd 1
global curses_initialised_setupterm
curses_initialised_setupterm: resd 1
global curses_initialised_color
curses_initialised_color:   resd 1
curses_nv_inited:           resd 1

section .text

;; ============================================================================
;; curses_raise_err(rdi = const char *msg) -> rax = 0
;; Sets `_curses.error(msg)` as the pending exception.
;; Fails: 0
;; ============================================================================
global curses_raise_err
DEF_FUNC curses_raise_err, 0
    mov rsi, rdi
    mov rdi, [rel curses_error_type]
    call set_exception
    RET_NULL
    leave
    ret
END_FUNC curses_raise_err

;; ============================================================================
;; curses_check_err(edi = rc, rsi = const char *fn_name) -> None Value or 0
;; Returns None when rc != ERR (-1), else raises `_curses.error`.
;; Fails: 0
;; ============================================================================
global curses_check_err
DEF_FUNC curses_check_err, 0
    cmp edi, ERR_VAL
    je .err
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.err:
    CSTRING rdi, "curses function returned ERR"
    call curses_raise_err               ; err: returns 0 with error pending
    leave
    ret
END_FUNC curses_check_err

;; ============================================================================
;; curses_req_init() -> eax = 1 ok, 0 with _curses.error pending
;; Fails: 0
;; ============================================================================
global curses_req_init
DEF_FUNC curses_req_init, 0
    cmp dword [rel curses_initialised], 0
    jne .ok
    CSTRING rdi, "must call initscr() first"
    call curses_raise_err               ; err: returns 0
    leave
    ret
.ok:
    mov eax, 1
    leave
    ret
END_FUNC curses_req_init

;; ============================================================================
;; curses_req_setupterm() -> eax = 1 ok, 0 with _curses.error pending
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL curses_req_setupterm, 0
    cmp dword [rel curses_initialised_setupterm], 0
    jne .ok
    CSTRING rdi, "must call (at least) setupterm() first"
    call curses_raise_err               ; err: returns 0
    leave
    ret
.ok:
    mov eax, 1
    leave
    ret
END_FUNC curses_req_setupterm

;; ============================================================================
;; curses_req_color() -> eax = 1 ok, 0 with _curses.error pending
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL curses_req_color, 0
    cmp dword [rel curses_initialised_color], 0
    jne .ok
    CSTRING rdi, "must call start_color() first"
    call curses_raise_err               ; err: returns 0
    leave
    ret
.ok:
    mov eax, 1
    leave
    ret
END_FUNC curses_req_color

;; ============================================================================
;; curses_int_arg(rdi = Value) -> rax = i64 (check ERR_M1 for error)
;; Fails: -1
;; ============================================================================
global curses_int_arg
DEF_FUNC curses_int_arg, 8
    push rbx
    mov rbx, rdi
    call int_is_integer
    test eax, eax
    jz .bad_type
    mov rdi, rbx
    call obj_as_index
    ERR_M1 .fail
    push rax
    sub rsp, 8
    mov rdi, rbx
    call int_fits_i64
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jz .overflow
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "an integer is required", .fail
.overflow:
    FAIL exc_OverflowError_type, "Python int too large to convert to C long", .fail
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC curses_int_arg

;; ============================================================================
;; curses_int_in_range(rdi = Value, rsi = lo, rdx = hi, rcx = err_msg)
;;   -> rax = i64 val, edx = 0 on ok; edx = 1 with exception pending on error
;; Raises TypeError for non-int, ValueError for out-of-range or >64-bit ints.
;; ============================================================================
CIR_LO    equ 8
CIR_HI    equ 16
CIR_MSG   equ 24
CIR_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL curses_int_in_range, CIR_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CIR_LO], rsi
    mov [rbp - CIR_HI], rdx
    mov [rbp - CIR_MSG], rcx
    call int_is_integer
    test eax, eax
    jz .bad_type
    mov rdi, rbx
    call int_fits_i64
    test eax, eax
    jz .out_of_range
    mov rdi, rbx
    call obj_as_index
    ERR_M1 .fail
    cmp rax, [rbp - CIR_LO]
    jl .out_of_range
    cmp rax, [rbp - CIR_HI]
    jg .out_of_range
    xor edx, edx
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "an integer is required", .fail
.out_of_range:
    lea rdi, [rel exc_ValueError_type]
    mov rsi, [rbp - CIR_MSG]
    call set_exception
.fail:
    xor eax, eax
    mov edx, 1
    pop rbx
    leave
    ret
END_FUNC curses_int_in_range

;; ============================================================================
;; curses_ch_arg(rdi = Value) -> rax = chtype (check ERR_M1 for error)
;; Accepts int, 1-char str (ASCII/Latin-1 codepoint), or 1-byte bytes.
;; Fails: -1
;; ============================================================================
global curses_ch_arg
DEF_FUNC curses_ch_arg, 8
    push rbx
    mov rbx, rdi
    test rdi, rdi
    jz .bad_type
    V_TEST_PTR rdi, rax
    ja .is_int
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .is_str
    IS_TYPE rax, bytes_type
    je .is_bytes
.is_int:
    mov rdi, rbx
    call curses_int_arg                 ; err: -1 propagated directly
    pop rbx
    leave
    ret
.is_bytes:
    cmp qword [rbx + PyBytesObject.ob_size], 1
    jne .bad_len
    movzx eax, byte [rbx + PyBytesObject.data]
    pop rbx
    leave
    ret
.is_str:
    mov rcx, [rbx + PyStrObject.ob_size]
    test rcx, rcx
    jz .bad_len
    movzx eax, byte [rbx + PyStrObject.data]
    cmp rcx, 1
    je .str_one_ascii
    ; Decode 2-, 3-, or 4-byte UTF-8 single codepoint (verify exact single char)
    cmp al, 0xC0
    jb .bad_len
    cmp al, 0xE0
    jb .str_u2
    cmp al, 0xF0
    jb .str_u3
    cmp rcx, 4
    jne .bad_len
    and eax, 0x07
    shl eax, 18
    movzx edx, byte [rbx + PyStrObject.data + 1]
    and edx, 0x3F
    shl edx, 12
    or eax, edx
    movzx edx, byte [rbx + PyStrObject.data + 2]
    and edx, 0x3F
    shl edx, 6
    or eax, edx
    movzx edx, byte [rbx + PyStrObject.data + 3]
    and edx, 0x3F
    or eax, edx
    pop rbx
    leave
    ret
.str_u3:
    cmp rcx, 3
    jne .bad_len
    and eax, 0x0F
    shl eax, 12
    movzx edx, byte [rbx + PyStrObject.data + 1]
    and edx, 0x3F
    shl edx, 6
    or eax, edx
    movzx edx, byte [rbx + PyStrObject.data + 2]
    and edx, 0x3F
    or eax, edx
    pop rbx
    leave
    ret
.str_u2:
    cmp rcx, 2
    jne .bad_len
    and eax, 0x1F
    shl eax, 6
    movzx edx, byte [rbx + PyStrObject.data + 1]
    and edx, 0x3F
    or eax, edx
    pop rbx
    leave
    ret
.str_one_ascii:
    pop rbx
    leave
    ret
.bad_len:
    FAIL exc_TypeError_type, "expecting string of length 1", .fail
.bad_type:
    FAIL exc_TypeError_type, "int or single character expected", .fail
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC curses_ch_arg

;; ============================================================================
;; curses_bytes_or_str(rdi = Value) -> rax = const char*, rdx = len, or rax = 0
;; Validates str or bytes (no embedded NUL). Borrows directly from object data.
;; Fails: 0
;; ============================================================================
global curses_bytes_or_str
DEF_FUNC curses_bytes_or_str, 8
    push rbx
    mov rbx, rdi
    V_TEST_PTR rdi, rax
    ja .bad_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .is_str
    IS_TYPE rax, bytes_type
    je .is_bytes
    jmp .bad_type
.is_str:
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul
    lea rax, [rbx + PyStrObject.data]
    mov rdx, [rbx + PyStrObject.ob_size]
    pop rbx
    leave
    ret
.is_bytes:
    lea rdi, [rbx + PyBytesObject.data]
    call ap_strlen
    cmp rax, [rbx + PyBytesObject.ob_size]
    jne .bad_nul
    lea rax, [rbx + PyBytesObject.data]
    mov rdx, [rbx + PyBytesObject.ob_size]
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "expecting str or bytes", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC curses_bytes_or_str

;; ============================================================================
;; curses_set_dict_int(rdi = dict, rsi = name cstr, rdx = i64 val) -> void
;; ============================================================================
CSDI_DICT  equ 8
CSDI_KEY   equ 16
CSDI_VAL   equ 24
CSDI_FRAME equ 32                       ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL curses_set_dict_int, CSDI_FRAME
    mov [rbp - CSDI_DICT], rdi
    push rdx
    sub rsp, 8
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - CSDI_KEY], rax
    add rsp, 8
    pop rdi
    call val_from_i64
    mov [rbp - CSDI_VAL], rax
    mov rdi, [rbp - CSDI_DICT]
    mov rsi, [rbp - CSDI_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - CSDI_KEY]
    call obj_decref
    mov rax, [rbp - CSDI_VAL]
    DECREF_V rax, rcx
    leave
    ret
END_FUNC curses_set_dict_int

;; ============================================================================
;; curses_update_lines_cols_impl() -> void
;; Writes LINES and COLS into _curses.__dict__ (and curses.__dict__ if loaded).
;; ============================================================================
CULC_KEY   equ 8
CULC_FRAME equ 16                       ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL curses_update_lines_cols_impl, CULC_FRAME
    mov rdi, [rel curses_mod_dict]
    test rdi, rdi
    jz .done
    CSTRING rsi, "LINES"
    movsxd rdx, dword [rel LINES]
    call curses_set_dict_int
    mov rdi, [rel curses_mod_dict]
    CSTRING rsi, "COLS"
    movsxd rdx, dword [rel COLS]
    call curses_set_dict_int
    ; Also update sys.modules['curses'] if present
    mov rax, [rel sys_modules_dict]
    test rax, rax
    jz .done
    CSTRING rdi, "curses"
    call str_from_cstr_heap
    test rax, rax
    jz .done
    mov [rbp - CULC_KEY], rax
    mov rdi, [rel sys_modules_dict]
    mov rsi, rax
    extern dict_get
    call dict_get                       ; err: checked via test rax, rax
    push rax
    sub rsp, 8
    mov rdi, [rbp - CULC_KEY]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .done
    V_TEST_PTR rax, rcx
    ja .drop_mod
    extern module_type
    IS_OBJ_TYPE rax, module_type
    jne .drop_mod
    mov rdi, [rax + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .drop_mod
    push rax
    sub rsp, 8
    CSTRING rsi, "LINES"
    movsxd rdx, dword [rel LINES]
    call curses_set_dict_int
    mov rax, [rsp + 8]
    mov rdi, [rax + PyModuleObject.mod_dict]
    CSTRING rsi, "COLS"
    movsxd rdx, dword [rel COLS]
    call curses_set_dict_int
    add rsp, 8
    pop rax
.drop_mod:
    DECREF_V rax, rcx
.done:
    leave
    ret
END_FUNC curses_update_lines_cols_impl

;; ============================================================================
;; Module functions: Lifecycle & setup
;; ============================================================================

;; cur_initscr(rdi = args, rsi = nargs) -> PyCursesWindowObject* or 0
DEF_FUNC_LOCAL cur_initscr, 24          ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "initscr() takes no keyword arguments", .fail
    cmp dword [rel curses_initialised], 0
    je .first_init
    ; Already initialized: return stdscr wrapper (refresh re-enters visual mode
    ; if endwin() was called, matching CPython's PyCurses_InitScr).
    call isendwin wrt ..plt
    test al, al
    jz .ret_stdscr
    mov rdi, [rel stdscr]
    extern wrefresh
    call wrefresh wrt ..plt
.ret_stdscr:
    call curses_update_lines_cols_impl
    mov rdi, [rel stdscr]
    mov esi, 1
    call curses_win_new                 ; err: returned directly
    pop rbx
    leave
    ret
.first_init:
    call initscr wrt ..plt
    test rax, rax
    jz .init_err
    mov dword [rel curses_initialised], 1
    mov dword [rel curses_initialised_setupterm], 1
    mov [rbp - CF_S8], rax
    ; Populate LINES, COLS, and all 43 ACS_* constants in _curses.__dict__
    call curses_update_lines_cols_impl
    lea rbx, [rel cur_acs_table]
.acs_loop:
    mov rsi, [rbx]
    test rsi, rsi
    jz .acs_done
    movzx eax, byte [rbx + 8]
    lea rcx, [rel acs_map]
    mov edx, dword [rcx + rax*4]        ; chtype is uint32_t
    mov rdi, [rel curses_mod_dict]
    call curses_set_dict_int
    add rbx, 16
    jmp .acs_loop
.acs_done:
    mov rdi, [rbp - CF_S8]              ; stdscr WINDOW*
    mov esi, 1                          ; is_stdscr = 1
    call curses_win_new                 ; err: returned directly
    pop rbx
    leave
    ret
.init_err:
    CSTRING rdi, "initscr() returned NULL"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_initscr

;; cur_setupterm(rdi = args, rsi = nargs) -> None or 0
;; setupterm(term=None, fd=-1)
CST_ARGS  equ 8
CST_KW1   equ 16                        ; fd (index 1)
CST_KW0   equ 24                        ; term (index 0, lowest addr!)
CST_ERR   equ 32
CST_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL cur_setupterm, CST_FRAME
    push rbx
    mov [rbp - CST_ARGS], rdi
    mov qword [rbp - CST_KW0], 0
    mov qword [rbp - CST_KW1], 0
    lea rdx, [rel cur_setupterm_kwnames]
    lea rcx, [rbp - CST_KW0]
    CSTRING r8, "setupterm"
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 2
    ja .too_many
    mov r8, [rbp - CST_ARGS]
    xor ecx, ecx
.fill:
    cmp rcx, rax
    jae .have_args
    cmp qword [rbp - CST_KW0 + rcx*8], 0
    jne .dup
    mov rdx, [r8 + rcx*8]
    mov [rbp - CST_KW0 + rcx*8], rdx
    inc rcx
    jmp .fill
.have_args:
    ; term: NULL or cstr
    xor ebx, ebx
    mov rdi, [rbp - CST_KW0]
    test rdi, rdi
    jz .have_term
    LOAD_NONE rax
    cmp rdi, rax
    je .have_term
    call curses_bytes_or_str
    ERR_NULL .fail
    mov rbx, rax
.have_term:
    ; fd: sys.stdout's when it is omitted or -1
    mov rdi, [rbp - CST_KW1]
    test rdi, rdi
    jz .stdout
    call curses_int_arg
    ERR_M1 .fail
    mov esi, eax
    cmp eax, -1
    jne .do_call
.stdout:
    extern print_sink_resolve
    call print_sink_resolve
    test rax, rax
    jz .no_stdout
    mov [rbp - CST_KW1], rax
    mov rdi, rax
    extern posix_fildes_arg
    call posix_fildes_arg       ; err: -1 checked once the stream is released
    mov rdi, [rbp - CST_KW1]
    mov [rbp - CST_KW1], rax
    DECREF_V rdi, rcx
    mov rax, [rbp - CST_KW1]
    ERR_M1 .fail
    mov esi, eax
.do_call:
    mov rdi, rbx
    lea rdx, [rbp - CST_ERR]
    call setupterm wrt ..plt
    cmp eax, ERR_VAL
    je .st_err
    mov dword [rel curses_initialised_setupterm], 1
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.st_err:
    mov eax, dword [rbp - CST_ERR]
    CSTRING rdi, "setupterm: could not find terminfo database"
    cmp eax, -1
    je .raise_st
    CSTRING rdi, "setupterm: could not find terminal"
    test eax, eax
    je .raise_st
    CSTRING rdi, "setupterm: unknown error"
.raise_st:
    call curses_raise_err               ; err: returns 0
    pop rbx
    leave
    ret
.no_stdout:
    CSTRING rdi, "lost sys.stdout"
    call curses_raise_err               ; err: returns 0
    jmp .fail
.too_many:
    FAIL exc_TypeError_type, "setupterm() takes at most 2 arguments", .fail
.dup:
    FAIL exc_TypeError_type, "setupterm() got multiple values for argument", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_setupterm

;; cur_update_lines_cols(rdi = args, rsi = nargs) -> None
DEF_FUNC_LOCAL cur_update_lines_cols, 0
    NO_KEYWORDS_RET "update_lines_cols() takes no keyword arguments", .fail
    call curses_update_lines_cols_impl
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_update_lines_cols

;; cur_newwin(rdi = args, rsi = nargs) -> window or 0
;; newwin(nlines, ncols [, begin_y, begin_x])
CNW_Y     equ 8
CNW_X     equ 16
CNW_BY    equ 24
CNW_BX    equ 32
CNW_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL cur_newwin, CNW_FRAME
    push rbx
    NO_KEYWORDS_RET "newwin() takes no keyword arguments", .fail
    mov rbx, rdi
    cmp rsi, 2
    je .two
    cmp rsi, 4
    je .four
    FAIL exc_TypeError_type, "newwin() requires 2 or 4 arguments", .fail
.two:
    mov qword [rbp - CNW_BY], 0
    mov qword [rbp - CNW_BX], 0
    jmp .parse_yx
.four:
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CNW_BY], rax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CNW_BX], rax
.parse_yx:
    call curses_req_init
    ERR_NULL .fail
    mov rdi, [rbx]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CNW_Y], rax
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CNW_X], rax

    mov edi, dword [rbp - CNW_Y]
    mov esi, dword [rbp - CNW_X]
    mov edx, dword [rbp - CNW_BY]
    mov ecx, dword [rbp - CNW_BX]
    call newwin wrt ..plt
    test rax, rax
    jz .null_err
    mov rdi, rax
    xor esi, esi
    call curses_win_new                 ; err: returned directly
    pop rbx
    leave
    ret
.null_err:
    CSTRING rdi, "curses function returned NULL"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_newwin

;; cur_newpad(rdi = args, rsi = nargs) -> window or 0
DEF_FUNC_LOCAL cur_newpad, 24           ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "newpad() takes no keyword arguments", .fail
    mov rbx, rdi
    call curses_req_init
    ERR_NULL .fail
    mov rdi, [rbx]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov esi, eax
    mov edi, dword [rbp - CF_S8]
    call newpad wrt ..plt
    test rax, rax
    jz .null_err
    mov rdi, rax
    xor esi, esi
    call curses_win_new                 ; err: returned directly
    pop rbx
    leave
    ret
.null_err:
    CSTRING rdi, "curses function returned NULL"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_newpad

;; cur_start_color(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_start_color, 0
    NO_KEYWORDS_RET "start_color() takes no keyword arguments", .fail
    call curses_req_init
    ERR_NULL .fail
    call start_color wrt ..plt
    cmp eax, ERR_VAL
    je .err
    mov dword [rel curses_initialised_color], 1
    mov rdi, [rel curses_mod_dict]
    CSTRING rsi, "COLORS"
    movsxd rdx, dword [rel COLORS]
    call curses_set_dict_int
    mov rdi, [rel curses_mod_dict]
    CSTRING rsi, "COLOR_PAIRS"
    movsxd rdx, dword [rel COLOR_PAIRS]
    call curses_set_dict_int
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.err:
    CSTRING rdi, "start_color() returned ERR"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_start_color

;; Macro for 0-arg functions returning ERR/OK (require initscr unless %3==0)
%macro DEF_CUR_VOID0 3                  ; %1=py_name, %2=c_sym, %3=req_init (1 or 0)
;; cur_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_%1, 0
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
%if %3 == 1
    call curses_req_init
    ERR_NULL .fail
%endif
    call %2 wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_%1
%endmacro

;; Macro for 0-arg functions returning bool (require initscr if %3==1, setupterm if %3==2)
%macro DEF_CUR_BOOL0 3
;; cur_%1(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL cur_%1, 0
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
%if %3 == 1
    call curses_req_init
    ERR_NULL .fail
%elif %3 == 2
    call curses_req_setupterm
    ERR_NULL .fail
%endif
    call %2 wrt ..plt
    test al, al
    jz .ret_false
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.ret_false:
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_%1
%endmacro

;; Macro for 0-arg functions returning int
%macro DEF_CUR_INT0 3
;; cur_%1(rdi = args, rsi = nargs) -> int Value or 0
DEF_FUNC_LOCAL cur_%1, 0
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
%if %3 == 1
    call curses_req_init
    ERR_NULL .fail
%elif %3 == 2
    call curses_req_setupterm
    ERR_NULL .fail
%endif
    call %2 wrt ..plt
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_%1
%endmacro

;; Macro for 0-arg functions returning 1-byte bytes (erasechar, killchar)
%macro DEF_CUR_CHAR0 3                  ; %3 = 1 when it needs initscr()
;; cur_%1(rdi = args, rsi = nargs) -> bytes or 0
DEF_FUNC_LOCAL cur_%1, 16
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
%if %3 == 1
    call curses_req_init
    ERR_NULL .fail
%endif
    call %2 wrt ..plt
    mov byte [rbp - CF_S8], al
    lea rdi, [rbp - CF_S8]
    mov esi, 1
    call bytes_from_data
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_%1
%endmacro

;; Macro for 0-arg functions returning C-string bytes (longname, termname)
%macro DEF_CUR_BYTES0 3
;; cur_%1(rdi = args, rsi = nargs) -> bytes or 0
DEF_FUNC_LOCAL cur_%1, 0
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
%if %3 == 1
    call curses_req_init
    ERR_NULL .fail
%elif %3 == 2
    call curses_req_setupterm
    ERR_NULL .fail
%endif
    call %2 wrt ..plt
    test rax, rax
    jz .empty
    push rax
    sub rsp, 8
    mov rdi, rax
    call ap_strlen
    mov rsi, rax
    add rsp, 8
    pop rdi
    call bytes_from_data
    leave
    ret
.empty:
    lea rdi, [rel cur_s_empty]
    xor esi, esi
    call bytes_from_data
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_%1
%endmacro

;; Macro for optional 0-or-1 bool flag toggle (cbreak/nocbreak, echo/noecho, nl/nonl, raw/noraw)
%macro DEF_CUR_TOGGLE 3                 ; %1=py_name, %2=on_sym, %3=off_sym
;; cur_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_%1, 8
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, rdi
    push rsi
    sub rsp, 8
    call curses_req_init                ; err: checked via test ecx, ecx below
    mov ecx, eax
    add rsp, 8
    pop rsi
    test ecx, ecx
    jz .fail
    test rsi, rsi
    jz .turn_on
    mov rdi, [rbx]
    call obj_is_true
    ERR_M1 .fail
    test eax, eax
    jz .turn_off
.turn_on:
    call %2 wrt ..plt
    jmp .chk
.turn_off:
    call %3 wrt ..plt
.chk:
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_%1
%endmacro

;; Macro for 1-int arg -> ERR/OK
%macro DEF_CUR_INT1_VOID 3              ; %1=py_name, %2=c_sym, %3=req_init
;; cur_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_%1, 8
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_int_arg
    ERR_M1 .fail
    mov rbx, rax
%if %3 == 1
    call curses_req_init
    ERR_NULL .fail
%endif
    mov rax, rbx
    mov edi, eax
    call %2 wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_%1
%endmacro

DEF_CUR_VOID0 beep, beep, 1
DEF_CUR_VOID0 def_prog_mode, def_prog_mode, 1
DEF_CUR_VOID0 def_shell_mode, def_shell_mode, 1
DEF_CUR_VOID0 doupdate, doupdate, 1
DEF_CUR_VOID0 endwin, endwin, 1
DEF_CUR_VOID0 flash, flash, 1
DEF_CUR_VOID0 flushinp, flushinp, 1
DEF_CUR_VOID0 nocbreak, nocbreak, 1
DEF_CUR_VOID0 noecho, noecho, 1
DEF_CUR_VOID0 nonl, nonl, 1
DEF_CUR_VOID0 noraw, noraw, 1
DEF_CUR_VOID0 reset_prog_mode, reset_prog_mode, 1
DEF_CUR_VOID0 reset_shell_mode, reset_shell_mode, 1
DEF_CUR_VOID0 resetty, resetty, 1
DEF_CUR_VOID0 savetty, savetty, 1
DEF_CUR_VOID0 use_default_colors, use_default_colors, 1

DEF_CUR_TOGGLE cbreak, cbreak, nocbreak
DEF_CUR_TOGGLE echo, echo, noecho
DEF_CUR_TOGGLE nl, nl, nonl
DEF_CUR_TOGGLE raw, raw, noraw
DEF_CUR_TOGGLE qiflush, qiflush, noqiflush

DEF_CUR_BOOL0 can_change_color, can_change_color, 1
DEF_CUR_BOOL0 has_colors, has_colors, 1
DEF_CUR_BOOL0 has_ic, has_ic, 1
DEF_CUR_BOOL0 has_il, has_il, 1
DEF_CUR_BOOL0 isendwin, isendwin, 1

DEF_CUR_INT0 baudrate, baudrate, 1
DEF_CUR_INT0 termattrs, termattrs, 1

DEF_CUR_CHAR0 erasechar, erasechar, 1
DEF_CUR_CHAR0 killchar, killchar, 0

DEF_CUR_BYTES0 longname, longname, 1
DEF_CUR_BYTES0 termname, termname, 2

DEF_CUR_INT1_VOID halfdelay, halfdelay, 1
DEF_CUR_INT1_VOID delay_output, delay_output, 1
DEF_CUR_INT1_VOID typeahead, typeahead, 1
DEF_CUR_INT1_VOID set_escdelay, set_escdelay, 0
DEF_CUR_INT1_VOID set_tabsize, set_tabsize, 0

;; cur_noqiflush(rdi = args, rsi = nargs) -> None
DEF_FUNC_LOCAL cur_noqiflush, 8
    push rbx
    NO_KEYWORDS_RET "noqiflush() takes no keyword arguments", .fail
    call curses_req_init
    ERR_NULL .fail
    call noqiflush wrt ..plt
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_noqiflush

;; cur_filter(rdi = args, rsi = nargs) -> None
DEF_FUNC_LOCAL cur_filter, 0
    NO_KEYWORDS_RET "filter() takes no keyword arguments", .fail
    call filter wrt ..plt
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_filter

;; cur_use_env(rdi = args, rsi = nargs) -> None
DEF_FUNC_LOCAL cur_use_env, 0
    NO_KEYWORDS_RET "use_env() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call obj_is_true
    ERR_M1 .fail
    mov edi, eax
    call use_env wrt ..plt
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_use_env

;; cur_curs_set(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL cur_curs_set, 8
    push rbx
    NO_KEYWORDS_RET "curs_set() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_int_arg
    ERR_M1 .fail
    mov rbx, rax
    call curses_req_init
    ERR_NULL .fail
    mov rax, rbx
    mov edi, eax
    call curs_set wrt ..plt
    cmp eax, ERR_VAL
    je .err
    movsxd rdi, eax
    call val_from_i64
    pop rbx
    leave
    ret
.err:
    CSTRING rdi, "curs_set() returned ERR"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_curs_set

;; cur_napms(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL cur_napms, 8
    push rbx
    NO_KEYWORDS_RET "napms() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call curses_int_arg
    ERR_M1 .fail
    mov edi, eax
    call napms wrt ..plt
    movsxd rdi, eax
    call val_from_i64
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_napms

;; cur_meta(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_meta, 8
    push rbx
    NO_KEYWORDS_RET "meta() takes no keyword arguments", .fail
    mov rbx, [rdi]
    call curses_req_init
    ERR_NULL .fail
    mov rdi, rbx
    call obj_is_true
    ERR_M1 .fail
    mov rdi, [rel stdscr]
    mov esi, eax
    call meta wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_meta

;; cur_intrflush(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_intrflush, 8
    push rbx
    NO_KEYWORDS_RET "intrflush() takes no keyword arguments", .fail
    mov rbx, [rdi]
    call curses_req_init
    ERR_NULL .fail
    mov rdi, rbx
    call obj_is_true
    ERR_M1 .fail
    xor edi, edi
    mov esi, eax
    call intrflush wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_intrflush

;; cur_has_key(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL cur_has_key, 8
    push rbx
    NO_KEYWORDS_RET "has_key() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_int_arg
    ERR_M1 .fail
    mov rbx, rax
    call curses_req_init
    ERR_NULL .fail
    mov rax, rbx
    mov edi, eax
    call has_key wrt ..plt
    test eax, eax
    jz .f
    lea rax, [rel bool_true]
    INCREF rax
    pop rbx
    leave
    ret
.f:
    lea rax, [rel bool_false]
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_has_key

;; cur_keyname(rdi = args, rsi = nargs) -> bytes or 0
DEF_FUNC_LOCAL cur_keyname, 8
    push rbx
    NO_KEYWORDS_RET "keyname() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call curses_int_arg
    ERR_M1 .fail
    test eax, eax
    js .neg_err
    mov edi, eax
    call keyname wrt ..plt
    test rax, rax
    jz .empty
    mov rbx, rax
    mov rdi, rax
    call ap_strlen
    mov rdi, rbx
    mov rsi, rax
    call bytes_from_data
    pop rbx
    leave
    ret
.empty:
    lea rdi, [rel cur_s_empty]
    xor esi, esi
    call bytes_from_data
    pop rbx
    leave
    ret
.neg_err:
    FAIL exc_ValueError_type, "invalid key number", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_keyname

;; cur_unctrl(rdi = args, rsi = nargs) -> bytes or 0
DEF_FUNC_LOCAL cur_unctrl, 8
    push rbx
    NO_KEYWORDS_RET "unctrl() takes no keyword arguments", .fail
    mov rbx, [rdi]
    call curses_req_init
    ERR_NULL .fail
    mov rdi, rbx
    call curses_ch_arg
    ERR_M1 .fail
    mov edi, eax
    call unctrl wrt ..plt
    test rax, rax
    jz .empty
    mov rbx, rax
    mov rdi, rax
    call ap_strlen
    mov rdi, rbx
    mov rsi, rax
    call bytes_from_data
    pop rbx
    leave
    ret
.empty:
    lea rdi, [rel cur_s_empty]
    xor esi, esi
    call bytes_from_data
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_unctrl

;; cur_ungetch(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_ungetch, 8
    push rbx
    NO_KEYWORDS_RET "ungetch() takes no keyword arguments", .fail
    mov rbx, [rdi]
    call curses_req_init
    ERR_NULL .fail
    mov rdi, rbx
    call curses_ch_arg
    ERR_M1 .fail
    mov edi, eax
    call ungetch wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_ungetch

;; cur_unget_wch(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_unget_wch, 8
    push rbx
    NO_KEYWORDS_RET "unget_wch() takes no keyword arguments", .fail
    mov rbx, [rdi]
    call curses_req_init
    ERR_NULL .fail
    mov rdi, rbx
    call curses_ch_arg
    ERR_M1 .fail
    mov edi, eax
    call unget_wch wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_unget_wch

;; cur_get_escdelay(rdi = args, rsi = nargs) -> int
DEF_FUNC_LOCAL cur_get_escdelay, 0
    NO_KEYWORDS_RET "get_escdelay() takes no keyword arguments", .fail
    movsxd rdi, dword [rel ESCDELAY]
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_get_escdelay

;; cur_get_tabsize(rdi = args, rsi = nargs) -> int
DEF_FUNC_LOCAL cur_get_tabsize, 0
    NO_KEYWORDS_RET "get_tabsize() takes no keyword arguments", .fail
    movsxd rdi, dword [rel TABSIZE]
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_get_tabsize

;; cur_has_extended_color_support(rdi = args, rsi = nargs) -> True
DEF_FUNC_LOCAL cur_has_extended_color_support, 0
    NO_KEYWORDS_RET "has_extended_color_support() takes no keyword arguments", .fail
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_has_extended_color_support

;; cur_color_pair(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL cur_color_pair, 8
    push rbx
    NO_KEYWORDS_RET "color_pair() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_int_arg
    ERR_M1 .fail
    mov rbx, rax
    call curses_req_color
    ERR_NULL .fail
    mov rax, rbx
    mov edi, eax
    call COLOR_PAIR wrt ..plt
    mov edi, eax
    call val_from_i64
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_color_pair

;; cur_pair_number(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL cur_pair_number, 8
    push rbx
    NO_KEYWORDS_RET "pair_number() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_int_arg
    ERR_M1 .fail
    mov rbx, rax
    call curses_req_color
    ERR_NULL .fail
    mov rax, rbx
    mov edi, eax
    call PAIR_NUMBER wrt ..plt
    movsxd rdi, eax
    call val_from_i64
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_pair_number

;; cur_init_pair(rdi = args, rsi = nargs) -> None or 0
CIP_PAIR  equ 8
CIP_FG    equ 16
CIP_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cur_init_pair, CIP_FRAME
    push rbx
    NO_KEYWORDS_RET "init_pair() takes no keyword arguments", .fail
    mov rbx, rdi
    call curses_req_color
    ERR_NULL .fail
    mov rdi, [rbx]
    mov esi, 1
    movsxd rdx, dword [rel COLOR_PAIRS]
    dec rdx
    CSTRING rcx, "Color pair is greater than COLOR_PAIRS-1 or less than 1."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov [rbp - CIP_PAIR], rax
    mov rdi, [rbx + ARG1]
    mov rsi, -1
    movsxd rdx, dword [rel COLORS]
    dec rdx
    CSTRING rcx, "Color number is greater than COLORS-1 or less than -1."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov [rbp - CIP_FG], rax
    mov rdi, [rbx + ARG2]
    mov rsi, -1
    movsxd rdx, dword [rel COLORS]
    dec rdx
    CSTRING rcx, "Color number is greater than COLORS-1 or less than -1."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov edx, eax
    mov edi, dword [rbp - CIP_PAIR]
    mov esi, dword [rbp - CIP_FG]
    call init_extended_pair wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_init_pair

;; cur_init_color(rdi = args, rsi = nargs) -> None or 0
CIC_COL   equ 8
CIC_R     equ 16
CIC_G     equ 24
CIC_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cur_init_color, CIC_FRAME
    push rbx
    NO_KEYWORDS_RET "init_color() takes no keyword arguments", .fail
    mov rbx, rdi
    call curses_req_color
    ERR_NULL .fail
    mov rdi, [rbx]
    xor esi, esi
    movsxd rdx, dword [rel COLORS]
    dec rdx
    CSTRING rcx, "Color number is greater than COLORS-1 or less than 0."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov [rbp - CIC_COL], rax
    mov rdi, [rbx + ARG1]
    xor esi, esi
    mov edx, 1000
    CSTRING rcx, "Color component must be between 0 and 1000."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov [rbp - CIC_R], rax
    mov rdi, [rbx + ARG2]
    xor esi, esi
    mov edx, 1000
    CSTRING rcx, "Color component must be between 0 and 1000."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov [rbp - CIC_G], rax
    mov rdi, [rbx + ARG3]
    xor esi, esi
    mov edx, 1000
    CSTRING rcx, "Color component must be between 0 and 1000."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov ecx, eax
    mov edi, dword [rbp - CIC_COL]
    mov esi, dword [rbp - CIC_R]
    mov edx, dword [rbp - CIC_G]
    call init_extended_color wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_init_color

;; cur_color_content(rdi = args, rsi = nargs) -> (r, g, b) or 0
CCC_R     equ 8
CCC_G     equ 12
CCC_B     equ 16
CCC_TUP   equ 24
CCC_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cur_color_content, CCC_FRAME
    push rbx
    NO_KEYWORDS_RET "color_content() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    xor esi, esi
    movsxd rdx, dword [rel COLORS]
    dec rdx
    CSTRING rcx, "Color number is greater than COLORS-1 or less than 0."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov rbx, rax
    call curses_req_color
    ERR_NULL .fail
    mov rax, rbx
    mov edi, eax
    lea rsi, [rbp - CCC_R]
    lea rdx, [rbp - CCC_G]
    lea rcx, [rbp - CCC_B]
    call extended_color_content wrt ..plt
    cmp eax, ERR_VAL
    je .err
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .fail
    mov [rbp - CCC_TUP], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    movsxd rdi, dword [rbp - CCC_R]
    call val_from_i64
    mov [rbx], rax
    movsxd rdi, dword [rbp - CCC_G]
    call val_from_i64
    mov [rbx + 8], rax
    movsxd rdi, dword [rbp - CCC_B]
    call val_from_i64
    mov [rbx + 16], rax
    mov rax, [rbp - CCC_TUP]
    pop rbx
    leave
    ret
.err:
    CSTRING rdi, "color_content() returned ERR"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_color_content

;; cur_pair_content(rdi = args, rsi = nargs) -> (fg, bg) or 0
CPC_FG    equ 8
CPC_BG    equ 12
CPC_TUP   equ 24
CPC_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cur_pair_content, CPC_FRAME
    push rbx
    NO_KEYWORDS_RET "pair_content() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    xor esi, esi
    movsxd rdx, dword [rel COLOR_PAIRS]
    dec rdx
    CSTRING rcx, "Color pair is greater than COLOR_PAIRS-1 or less than 0."
    call curses_int_in_range
    test edx, edx
    jnz .fail
    mov rbx, rax
    call curses_req_color
    ERR_NULL .fail
    mov rax, rbx
    mov edi, eax
    lea rsi, [rbp - CPC_FG]
    lea rdx, [rbp - CPC_BG]
    call extended_pair_content wrt ..plt
    cmp eax, ERR_VAL
    je .err
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail
    mov [rbp - CPC_TUP], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    movsxd rdi, dword [rbp - CPC_FG]
    call val_from_i64
    mov [rbx], rax
    movsxd rdi, dword [rbp - CPC_BG]
    call val_from_i64
    mov [rbx + 8], rax
    mov rax, [rbp - CPC_TUP]
    pop rbx
    leave
    ret
.err:
    CSTRING rdi, "pair_content() returned ERR"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_pair_content

;; cur_getsyx(rdi = args, rsi = nargs) -> (y, x) or 0
DEF_FUNC_LOCAL cur_getsyx, 16
    NO_KEYWORDS_RET "getsyx() takes no keyword arguments", .fail
    call curses_req_init
    ERR_NULL .fail
    mov rdi, [rel curscr]
    test rdi, rdi
    jz .neg
    call getcury wrt ..plt
    mov [rbp - CF_S8], rax
    mov rdi, [rel curscr]
    call getcurx wrt ..plt
    mov [rbp - CF_S16], rax
    jmp .pack
.neg:
    mov qword [rbp - CF_S8], -1
    mov qword [rbp - CF_S16], -1
.pack:
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail
    push rax
    sub rsp, 8
    mov rdi, [rbp - CF_S8]
    call val_from_i64
    mov rcx, [rsp + 8]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rdi, [rbp - CF_S16]
    call val_from_i64
    mov rcx, [rsp + 8]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    add rsp, 8
    pop rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cur_getsyx

;; cur_setsyx(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_setsyx, 24           ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "setsyx() takes no keyword arguments", .fail
    mov rbx, rdi
    call curses_req_init
    ERR_NULL .fail
    mov rdi, [rbx]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov rdx, rax
    mov rsi, [rbp - CF_S8]
    ; setsyx(y, x) -> wmove(newscr/curscr) when y!=-1 && x!=-1
    cmp esi, -1
    jne .do_move
    cmp edx, -1
    je .done
.do_move:
    mov rdi, [rel curscr]
    test rdi, rdi
    jz .done
    extern wmove
    call wmove wrt ..plt
.done:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_setsyx

;; cur_resizeterm(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_resizeterm, 24       ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "resizeterm() takes no keyword arguments", .fail
    mov rbx, rdi
    call curses_req_init
    ERR_NULL .fail
    mov rdi, [rbx]
    call curses_int_arg
    ERR_M1 .fail
    cmp rax, -32768
    jl .overflow
    cmp rax, 32767
    jg .overflow
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    cmp rax, -32768
    jl .overflow
    cmp rax, 32767
    jg .overflow
    mov esi, eax
    mov edi, dword [rbp - CF_S8]
    call resizeterm wrt ..plt
    cmp eax, ERR_VAL
    je .err
    call curses_update_lines_cols_impl
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.overflow:
    FAIL exc_OverflowError_type, "signed short integer is out of range", .fail
.err:
    CSTRING rdi, "resizeterm() returned ERR"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_resizeterm

;; cur_resize_term(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_resize_term, 24      ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "resize_term() takes no keyword arguments", .fail
    mov rbx, rdi
    call curses_req_init
    ERR_NULL .fail
    mov rdi, [rbx]
    call curses_int_arg
    ERR_M1 .fail
    cmp rax, -32768
    jl .overflow
    cmp rax, 32767
    jg .overflow
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    cmp rax, -32768
    jl .overflow
    cmp rax, 32767
    jg .overflow
    mov esi, eax
    mov edi, dword [rbp - CF_S8]
    call resize_term wrt ..plt
    cmp eax, ERR_VAL
    je .err
    call curses_update_lines_cols_impl
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.overflow:
    FAIL exc_OverflowError_type, "signed short integer is out of range", .fail
.err:
    CSTRING rdi, "resize_term() returned ERR"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_resize_term

;; cur_is_term_resized(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL cur_is_term_resized, 24  ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "is_term_resized() takes no keyword arguments", .fail
    mov rbx, rdi
    call curses_req_init
    ERR_NULL .fail
    mov rdi, [rbx]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov esi, eax
    mov edi, dword [rbp - CF_S8]
    call is_term_resized wrt ..plt
    test al, al
    jz .f
    lea rax, [rel bool_true]
    INCREF rax
    pop rbx
    leave
    ret
.f:
    lea rax, [rel bool_false]
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_is_term_resized

;; cur_tigetflag(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL cur_tigetflag, 8
    push rbx
    NO_KEYWORDS_RET "tigetflag() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_bytes_or_str
    ERR_NULL .fail
    mov rbx, rax
    call curses_req_setupterm
    ERR_NULL .fail
    mov rdi, rbx
    call tigetflag wrt ..plt
    movsxd rdi, eax
    call val_from_i64
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_tigetflag

;; cur_tigetnum(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL cur_tigetnum, 8
    push rbx
    NO_KEYWORDS_RET "tigetnum() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_bytes_or_str
    ERR_NULL .fail
    mov rbx, rax
    call curses_req_setupterm
    ERR_NULL .fail
    mov rdi, rbx
    call tigetnum wrt ..plt
    movsxd rdi, eax
    call val_from_i64
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_tigetnum

;; cur_tigetstr(rdi = args, rsi = nargs) -> bytes or None or 0
DEF_FUNC_LOCAL cur_tigetstr, 8
    push rbx
    NO_KEYWORDS_RET "tigetstr() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_bytes_or_str
    ERR_NULL .fail
    mov rbx, rax
    call curses_req_setupterm
    ERR_NULL .fail
    mov rdi, rbx
    call tigetstr wrt ..plt
    test rax, rax
    jz .ret_none
    cmp rax, -1
    je .ret_none
    mov rbx, rax
    mov rdi, rax
    call ap_strlen
    mov rdi, rbx
    mov rsi, rax
    call bytes_from_data
    pop rbx
    leave
    ret
.ret_none:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_tigetstr

;; cur_tparm(rdi = args, rsi = nargs) -> bytes or 0
;; tparm(str [, p1..p9])
CTP_STR   equ 8
CTP_P     equ 80                        ; 9 qwords [rbp-80 .. rbp-16]
CTP_FRAME equ 88                        ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL cur_tparm, CTP_FRAME
    push rbx
    NO_KEYWORDS_RET "tparm() takes no keyword arguments", .fail
    mov rbx, rdi
    push rsi
    sub rsp, 8
    call curses_req_setupterm           ; err: checked via test ecx, ecx below
    mov ecx, eax
    add rsp, 8
    pop rsi
    test ecx, ecx
    jz .fail
    cmp rsi, 10
    jg .too_many
    ; Zero p1..p9
    xor ecx, ecx
.zloop:
    mov qword [rbp - CTP_P + rcx*8], 0
    inc ecx
    cmp ecx, 9
    jl .zloop
    ; arg 0: bytes/str
    push rsi
    sub rsp, 8
    mov rdi, [rbx]
    call curses_bytes_or_str            ; err: checked via test rdx, rdx below
    mov rdx, rax
    add rsp, 8
    pop rsi
    test rdx, rdx
    jz .fail
    mov [rbp - CTP_STR], rdx
    ; args 1..nargs-1 -> p0..p8
    mov ecx, 1
.aloop:
    cmp rcx, rsi
    jge .do_call
    push rsi
    push rcx
    mov rdi, [rbx + rcx*8]
    call curses_int_arg
    ERR_M1 .pop_fail
    pop rcx
    pop rsi
    mov [rbp - CTP_P + rcx*8 - 8], rax
    inc rcx
    jmp .aloop
.do_call:
    ; Call tparm(str, p0, p1, p2, p3, p4, p5, p6, p7, p8)
    ; 6 regs + 4 stack args = 32 bytes (16-aligned)
    sub rsp, 32
    mov rax, [rbp - CTP_P + 40]         ; p5
    mov [rsp], rax
    mov rax, [rbp - CTP_P + 48]         ; p6
    mov [rsp + 8], rax
    mov rax, [rbp - CTP_P + 56]         ; p7
    mov [rsp + 16], rax
    mov rax, [rbp - CTP_P + 64]         ; p8
    mov [rsp + 24], rax
    mov rdi, [rbp - CTP_STR]
    mov rsi, [rbp - CTP_P]              ; p0
    mov rdx, [rbp - CTP_P + 8]          ; p1
    mov rcx, [rbp - CTP_P + 16]         ; p2
    mov r8,  [rbp - CTP_P + 24]         ; p3
    mov r9,  [rbp - CTP_P + 32]         ; p4
    xor eax, eax
    call tparm wrt ..plt
    add rsp, 32
    test rax, rax
    jz .null_err
    mov rbx, rax
    mov rdi, rax
    call ap_strlen
    mov rdi, rbx
    mov rsi, rax
    call bytes_from_data
    pop rbx
    leave
    ret
.pop_fail:
    add rsp, 16
    jmp .fail
.too_many:
    FAIL exc_TypeError_type, "tparm() takes at most 10 arguments", .fail
.null_err:
    CSTRING rdi, "tparm() returned NULL"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_tparm

;; cur_putp(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cur_putp, 8
    push rbx
    NO_KEYWORDS_RET "putp() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_bytes_or_str
    ERR_NULL .fail
    mov rbx, rax
    call curses_req_setupterm
    ERR_NULL .fail
    mov rdi, rbx
    call putp wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_putp

;; cur_mousemask(rdi = args, rsi = nargs) -> (availmask, oldmask) or 0
CMM_OLD   equ 8
CMM_AVAIL equ 16
CMM_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cur_mousemask, CMM_FRAME
    push rbx
    NO_KEYWORDS_RET "mousemask() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_int_arg
    ERR_M1 .fail
    mov rbx, rax
    call curses_req_init
    ERR_NULL .fail
    mov rax, rbx
    mov qword [rbp - CMM_OLD], 0
    mov edi, eax
    lea rsi, [rbp - CMM_OLD]
    call mousemask wrt ..plt
    mov [rbp - CMM_AVAIL], rax
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail
    mov rbx, rax
    mov edi, dword [rbp - CMM_AVAIL]
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov edi, dword [rbp - CMM_OLD]
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_mousemask

;; cur_mouseinterval(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL cur_mouseinterval, 8
    push rbx
    NO_KEYWORDS_RET "mouseinterval() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    call curses_int_arg
    ERR_M1 .fail
    mov rbx, rax
    call curses_req_init
    ERR_NULL .fail
    mov rax, rbx
    mov edi, eax
    call mouseinterval wrt ..plt
    movsxd rdi, eax
    call val_from_i64
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_mouseinterval

;; cur_getmouse(rdi = args, rsi = nargs) -> (id, x, y, z, bstate) or 0
CGM_EV    equ 24                        ; MEVENT (20 bytes)
CGM_TUP   equ 32
CGM_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL cur_getmouse, CGM_FRAME
    push rbx
    NO_KEYWORDS_RET "getmouse() takes no keyword arguments", .fail
    call curses_req_init
    ERR_NULL .fail
    lea rdi, [rbp - CGM_EV]
    call getmouse wrt ..plt
    cmp eax, ERR_VAL
    je .err
    mov edi, 5
    call tuple_new
    test rax, rax
    jz .fail
    mov [rbp - CGM_TUP], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    movsx rdi, word [rbp - CGM_EV]      ; id
    call val_from_i64
    mov [rbx], rax
    movsxd rdi, dword [rbp - CGM_EV + 4] ; x
    call val_from_i64
    mov [rbx + 8], rax
    movsxd rdi, dword [rbp - CGM_EV + 8] ; y
    call val_from_i64
    mov [rbx + 16], rax
    movsxd rdi, dword [rbp - CGM_EV + 12] ; z
    call val_from_i64
    mov [rbx + 24], rax
    mov edi, dword [rbp - CGM_EV + 16]  ; bstate (uint32)
    call val_from_i64
    mov [rbx + 32], rax
    mov rax, [rbp - CGM_TUP]
    pop rbx
    leave
    ret
.err:
    CSTRING rdi, "getmouse() returned ERR"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_getmouse

;; cur_ungetmouse(rdi = args, rsi = nargs) -> None or 0
CUM_EV    equ 24
CUM_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cur_ungetmouse, CUM_FRAME
    push rbx
    NO_KEYWORDS_RET "ungetmouse() takes no keyword arguments", .fail
    mov rbx, rdi
    call curses_req_init
    ERR_NULL .fail
    mov rdi, [rbx]
    call curses_int_arg
    ERR_M1 .fail
    mov word [rbp - CUM_EV], ax
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov dword [rbp - CUM_EV + 4], eax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov dword [rbp - CUM_EV + 8], eax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    mov dword [rbp - CUM_EV + 12], eax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    mov dword [rbp - CUM_EV + 16], eax
    lea rdi, [rbp - CUM_EV]
    call ungetmouse wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_ungetmouse

;; cur_getwin(rdi = args, rsi = nargs) -> window or 0
;; Reads a window saved by win.putwin(file) from a Python binary file object.
CGW_FILE  equ 8
CGW_DATA  equ 16
CGW_FP    equ 24
CGW_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cur_getwin, CGW_FRAME
    push rbx
    NO_KEYWORDS_RET "getwin() takes no keyword arguments", .fail
    mov [rbp - CGW_FILE], rdi
    mov rbx, [rdi]
    call curses_req_init
    ERR_NULL .fail
    ; Call file.read() -> bytes
    CSTRING rdi, "read"
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref
    test rbx, rbx
    jz .bad_file
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call obj_call_n                     ; err: checked via test rax, rax below
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail
    mov [rbp - CGW_DATA], rax
    V_TEST_PTR rax, rcx
    ja .bad_data
    lea rcx, [rel bytes_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .bad_data
    ; Write bytes to tmpfile(), rewind, call getwin(fp), fclose(fp)
    extern tmpfile
    extern fwrite
    extern rewind
    call tmpfile wrt ..plt
    test rax, rax
    jz .drop_data_err
    mov [rbp - CGW_FP], rax
    mov rcx, [rbp - CGW_DATA]
    lea rdi, [rcx + PyBytesObject.data]
    mov esi, 1
    mov rdx, [rcx + PyBytesObject.ob_size]
    mov rcx, rax
    call fwrite wrt ..plt
    mov rdi, [rbp - CGW_FP]
    call rewind wrt ..plt
    mov rdi, [rbp - CGW_FP]
    call getwin wrt ..plt
    mov rbx, rax
    mov rdi, [rbp - CGW_FP]
    call fclose wrt ..plt
    mov rdi, [rbp - CGW_DATA]
    call obj_decref
    test rbx, rbx
    jz .gw_err
    mov rdi, rbx
    xor esi, esi
    call curses_win_new                 ; err: returned directly
    pop rbx
    leave
    ret
.bad_data:
    mov rdi, [rbp - CGW_DATA]
    DECREF_V rdi, rcx
.bad_file:
    FAIL exc_TypeError_type, "getwin() argument must be a binary file object", .fail
.drop_data_err:
    mov rdi, [rbp - CGW_DATA]
    call obj_decref
.gw_err:
    CSTRING rdi, "getwin() returned NULL"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cur_getwin

;; ============================================================================
;; curses_make_error_type(rdi = mod_name cstr) -> rax = error type or 0
;; ============================================================================
CME_NAME  equ 8
CME_BASES equ 16
CME_NS    equ 24
CME_KEY   equ 32
CME_VAL   equ 40
CME_RES   equ 48
CME_MOD   equ 56
CME_FRAME equ 64                        ; + 0 pushes = 64, 16-aligned
global curses_make_error_type
DEF_FUNC curses_make_error_type, CME_FRAME
    mov [rbp - CME_MOD], rdi
    CSTRING rdi, "error"
    call str_from_cstr_heap
    mov [rbp - CME_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - CME_BASES], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    lea rdx, [rel exc_Exception_type]
    INCREF rdx
    mov [rcx], rdx

    call dict_new
    mov [rbp - CME_NS], rax

    CSTRING rdi, "__module__"
    call str_from_cstr_heap
    mov [rbp - CME_KEY], rax
    mov rdi, [rbp - CME_MOD]
    call str_from_cstr_heap
    mov [rbp - CME_VAL], rax
    mov rdi, [rbp - CME_NS]
    mov rsi, [rbp - CME_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - CME_KEY]
    call obj_decref
    mov rdi, [rbp - CME_VAL]
    call obj_decref

    mov rdi, [rbp - CME_NAME]
    mov rsi, [rbp - CME_BASES]
    mov rdx, [rbp - CME_NS]
    call type_from_parts
    mov [rbp - CME_RES], rax
    mov rdi, [rbp - CME_NAME]
    call obj_decref
    mov rdi, [rbp - CME_BASES]
    call obj_decref
    ; CME_NS ownership was consumed by type_from_parts.
    mov rax, [rbp - CME_RES]
    leave
    ret
END_FUNC curses_make_error_type

;; ============================================================================
;; curses_build_ncurses_version() -> rax = ncurses_version structseq or 0
;; Parses major.minor.patch from runtime curses_version() string.
;; ============================================================================
CNV_MAJ   equ 8
CNV_MIN   equ 16
CNV_PAT   equ 24
CNV_OBJ   equ 32
CNV_FRAME equ 32                        ; + 1 push = 40 -> 40+8=48!
DEF_FUNC_LOCAL curses_build_ncurses_version, 40
    push rbx
    cmp dword [rel curses_nv_inited], 0
    jne .ready
    lea rdi, [rel ncurses_ver_type]
    call structseq_init_type
    mov dword [rel curses_nv_inited], 1
.ready:
    mov qword [rbp - CNV_MAJ], 6
    mov qword [rbp - CNV_MIN], 0
    mov qword [rbp - CNV_PAT], 0
    call curses_version wrt ..plt
    test rax, rax
    jz .build
    mov rbx, rax
    ; Skip to first digit
.skip:
    movzx eax, byte [rbx]
    test al, al
    jz .build
    cmp al, '0'
    jb .skip_n
    cmp al, '9'
    jbe .parse_maj
.skip_n:
    inc rbx
    jmp .skip
.parse_maj:
    xor ecx, ecx
.pm_loop:
    movzx eax, byte [rbx]
    sub eax, '0'
    cmp eax, 9
    ja .pm_done
    imul rcx, rcx, 10
    add rcx, rax
    inc rbx
    jmp .pm_loop
.pm_done:
    mov [rbp - CNV_MAJ], rcx
    cmp byte [rbx], '.'
    jne .build
    inc rbx
    xor ecx, ecx
.pn_loop:
    movzx eax, byte [rbx]
    sub eax, '0'
    cmp eax, 9
    ja .pn_done
    imul rcx, rcx, 10
    add rcx, rax
    inc rbx
    jmp .pn_loop
.pn_done:
    mov [rbp - CNV_MIN], rcx
    cmp byte [rbx], '.'
    jne .build
    inc rbx
    xor ecx, ecx
.pp_loop:
    movzx eax, byte [rbx]
    sub eax, '0'
    cmp eax, 9
    ja .pp_done
    imul rcx, rcx, 10
    add rcx, rax
    inc rbx
    jmp .pp_loop
.pp_done:
    mov [rbp - CNV_PAT], rcx
.build:
    lea rdi, [rel ncurses_ver_type]
    call structseq_new
    test rax, rax
    jz .fail
    mov [rbp - CNV_OBJ], rax
    mov rdi, [rbp - CNV_MAJ]
    call val_from_i64
    mov rdi, [rbp - CNV_OBJ]
    xor esi, esi
    mov rdx, rax
    call structseq_set
    mov rdi, [rbp - CNV_MIN]
    call val_from_i64
    mov rdi, [rbp - CNV_OBJ]
    mov esi, 1
    mov rdx, rax
    call structseq_set
    mov rdi, [rbp - CNV_PAT]
    call val_from_i64
    mov rdi, [rbp - CNV_OBJ]
    mov esi, 2
    mov rdx, rax
    call structseq_set
    mov rax, [rbp - CNV_OBJ]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC curses_build_ncurses_version

;; ============================================================================
;; curses_module_create() -> rax = PyModuleObject* or 0
;; ============================================================================
CMO_KEY   equ 8
CMO_VAL   equ 16
CMO_KEYBUF equ 96                       ; 64-byte scratch buffer for KEY_* names
CMO_FRAME equ 96                        ; + 2 pushes = 112, 16-aligned
global curses_module_create
DEF_FUNC curses_module_create, CMO_FRAME
    push rbx
    push r12

    call curses_win_init_type

    CSTRING rdi, "_curses"
    call curses_make_error_type
    test rax, rax
    jz .fail
    mov [rel curses_error_type], rax
    INCREF rax

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax
    mov [rel curses_mod_dict], r12

    ; error
    CSTRING rdi, "error"
    call str_from_cstr_heap
    mov [rbp - CMO_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rel curses_error_type]
    call dict_set_str
    mov rdi, [rbp - CMO_KEY]
    call obj_decref
    mov rdi, [rel curses_error_type]
    call obj_decref

    ; window type
    CSTRING rdi, "window"
    call str_from_cstr_heap
    mov [rbp - CMO_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel curses_win_type]
    call dict_set_str
    mov rdi, [rbp - CMO_KEY]
    call obj_decref

    ; version = __version__ = b"2.2"
    CSTRING rdi, "2.2"
    mov esi, 3
    call bytes_from_data
    mov [rbp - CMO_VAL], rax
    CSTRING rdi, "version"
    call str_from_cstr_heap
    mov [rbp - CMO_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CMO_VAL]
    call dict_set_str
    mov rdi, [rbp - CMO_KEY]
    call obj_decref
    CSTRING rdi, "__version__"
    call str_from_cstr_heap
    mov [rbp - CMO_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CMO_VAL]
    call dict_set_str
    mov rdi, [rbp - CMO_KEY]
    call obj_decref
    mov rdi, [rbp - CMO_VAL]
    call obj_decref

    ; ncurses_version structseq
    call curses_build_ncurses_version
    test rax, rax
    jz .fail
    mov [rbp - CMO_VAL], rax
    CSTRING rdi, "ncurses_version"
    call str_from_cstr_heap
    mov [rbp - CMO_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CMO_VAL]
    call dict_set_str
    mov rdi, [rbp - CMO_KEY]
    call obj_decref
    mov rdi, [rbp - CMO_VAL]
    call obj_decref

    ; Register all functions from cur_func_table: {name, fn, min, max} (32 bytes/row)
    lea rbx, [rel cur_func_table]
.fn_loop:
    mov rsi, [rbx]
    test rsi, rsi
    jz .fn_done
    mov rdi, [rbx + 8]
    mov rdx, [rbx + 16]
    mov rcx, [rbx + 24]
    call builtin_func_new_checked
    mov [rbp - CMO_VAL], rax
    mov rdi, [rbx]
    call str_from_cstr_heap
    mov [rbp - CMO_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CMO_VAL]
    call dict_set_str
    mov rdi, [rbp - CMO_KEY]
    call obj_decref
    mov rdi, [rbp - CMO_VAL]
    call obj_decref
    add rbx, 32
    jmp .fn_loop
.fn_done:

    ; Register all static integer constants
    lea rbx, [rel cur_const_table]
.c_loop:
    mov rsi, [rbx]
    test rsi, rsi
    jz .c_done
    mov rdi, r12
    mov rdx, [rbx + 8]
    call curses_set_dict_int
    add rbx, 16
    jmp .c_loop
.c_done:

    ; Populate KEY_* constants dynamically from keyname(KEY_MIN..KEY_MAX)
    mov ebx, KEY_MIN_VAL
.k_loop:
    cmp ebx, KEY_MAX_VAL
    jg .k_done
    mov edi, ebx
    call keyname wrt ..plt
    test rax, rax
    jz .k_next
    ; Only names starting with "KEY_" and containing no spaces
    cmp byte [rax], 'K'
    jne .k_next
    cmp byte [rax + 1], 'E'
    jne .k_next
    cmp byte [rax + 2], 'Y'
    jne .k_next
    cmp byte [rax + 3], '_'
    jne .k_next
    ; Copy to scratch buffer, dropping '(' and ')' (KEY_F(0) -> KEY_F0)
    lea rdi, [rbp - CMO_KEYBUF]
    xor ecx, ecx
.k_copy:
    movzx edx, byte [rax + rcx]
    test dl, dl
    jz .k_term
    cmp dl, ' '
    je .k_next
    cmp dl, ')'
    je .k_skip_ch
    cmp dl, '('
    je .k_skip_ch
    mov byte [rdi], dl
    inc rdi
.k_skip_ch:
    inc ecx
    cmp ecx, 60
    jl .k_copy
.k_term:
    mov byte [rdi], 0
    mov rdi, r12
    lea rsi, [rbp - CMO_KEYBUF]
    movsxd rdx, ebx
    call curses_set_dict_int
.k_next:
    inc ebx
    jmp .k_loop
.k_done:

    ; Wrap dict in module
    CSTRING rdi, "_curses"
    call str_from_cstr_heap
    mov [rbp - CMO_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - CMO_KEY]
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
END_FUNC curses_module_create

;; ============================================================================
;; Tables (.rodata / .data)
;; ============================================================================
%macro CUR_FN 4                         ; name, impl, min, max
    %defstr %%s %1
    [section .rodata.curnames]
    %%n: db %%s, 0
    __?SECT?__
    dq %%n, %2, %3, %4
%endmacro

%macro CUR_CONST 2                      ; name, val
    %defstr %%s %1
    [section .rodata.curnames]
    %%n: db %%s, 0
    __?SECT?__
    dq %%n, %2
%endmacro

%macro CUR_ACS 2                        ; name, char
    %defstr %%s %1
    [section .rodata.curnames]
    %%n: db %%s, 0
    __?SECT?__
    dq %%n, %2
%endmacro

section .rodata
cur_s_empty: db 0
cur_kw_term: db "term", 0
cur_kw_fd:   db "fd", 0
align 8
cur_setupterm_kwnames:
    dq cur_kw_term, cur_kw_fd, 0

nv_tname: db "curses.ncurses_version", 0
nv_f0:    db "major", 0
nv_f1:    db "minor", 0
nv_f2:    db "patch", 0
align 8
nv_fields:
    dq nv_f0, 0
    dq nv_f1, 1
    dq nv_f2, 2
align 8
nv_desc:
    dq 3
    dq 3
    dq nv_fields

align 8
cur_func_table:
    CUR_FN initscr,                     cur_initscr,                     0, 0
    CUR_FN setupterm,                   cur_setupterm,                   0, -4
    CUR_FN update_lines_cols,           cur_update_lines_cols,           0, 0
    CUR_FN newwin,                      cur_newwin,                      2, 4
    CUR_FN newpad,                      cur_newpad,                      2, 2
    CUR_FN start_color,                 cur_start_color,                 0, 0
    CUR_FN baudrate,                    cur_baudrate,                    0, 0
    CUR_FN beep,                        cur_beep,                        0, 0
    CUR_FN can_change_color,            cur_can_change_color,            0, 0
    CUR_FN cbreak,                      cur_cbreak,                      0, 1
    CUR_FN color_content,               cur_color_content,               1, 1
    CUR_FN color_pair,                  cur_color_pair,                  1, 1
    CUR_FN curs_set,                    cur_curs_set,                    1, 1
    CUR_FN def_prog_mode,               cur_def_prog_mode,               0, 0
    CUR_FN def_shell_mode,              cur_def_shell_mode,              0, 0
    CUR_FN delay_output,                cur_delay_output,                1, 1
    CUR_FN doupdate,                    cur_doupdate,                    0, 0
    CUR_FN echo,                        cur_echo,                        0, 1
    CUR_FN endwin,                      cur_endwin,                      0, 0
    CUR_FN erasechar,                   cur_erasechar,                   0, 0
    CUR_FN filter,                      cur_filter,                      0, 0
    CUR_FN flash,                       cur_flash,                       0, 0
    CUR_FN flushinp,                    cur_flushinp,                    0, 0
    CUR_FN get_escdelay,                cur_get_escdelay,                0, 0
    CUR_FN get_tabsize,                 cur_get_tabsize,                 0, 0
    CUR_FN getmouse,                    cur_getmouse,                    0, 0
    CUR_FN getsyx,                      cur_getsyx,                      0, 0
    CUR_FN getwin,                      cur_getwin,                      1, 1
    CUR_FN halfdelay,                   cur_halfdelay,                   1, 1
    CUR_FN has_colors,                  cur_has_colors,                  0, 0
    CUR_FN has_extended_color_support,  cur_has_extended_color_support,  0, 0
    CUR_FN has_ic,                      cur_has_ic,                      0, 0
    CUR_FN has_il,                      cur_has_il,                      0, 0
    CUR_FN has_key,                     cur_has_key,                     1, 1
    CUR_FN init_color,                  cur_init_color,                  4, 4
    CUR_FN init_pair,                   cur_init_pair,                   3, 3
    CUR_FN intrflush,                   cur_intrflush,                   1, 1
    CUR_FN is_term_resized,             cur_is_term_resized,             2, 2
    CUR_FN isendwin,                    cur_isendwin,                    0, 0
    CUR_FN keyname,                     cur_keyname,                     1, 1
    CUR_FN killchar,                    cur_killchar,                    0, 0
    CUR_FN longname,                    cur_longname,                    0, 0
    CUR_FN meta,                        cur_meta,                        1, 1
    CUR_FN mouseinterval,               cur_mouseinterval,               1, 1
    CUR_FN mousemask,                   cur_mousemask,                   1, 1
    CUR_FN napms,                       cur_napms,                       1, 1
    CUR_FN nl,                          cur_nl,                          0, 1
    CUR_FN nocbreak,                    cur_nocbreak,                    0, 0
    CUR_FN noecho,                      cur_noecho,                      0, 0
    CUR_FN nonl,                        cur_nonl,                        0, 0
    CUR_FN noqiflush,                   cur_noqiflush,                   0, 0
    CUR_FN noraw,                       cur_noraw,                       0, 0
    CUR_FN pair_content,                cur_pair_content,                1, 1
    CUR_FN pair_number,                 cur_pair_number,                 1, 1
    CUR_FN putp,                        cur_putp,                        1, 1
    CUR_FN qiflush,                     cur_qiflush,                     0, 1
    CUR_FN raw,                         cur_raw,                         0, 1
    CUR_FN reset_prog_mode,             cur_reset_prog_mode,             0, 0
    CUR_FN reset_shell_mode,            cur_reset_shell_mode,            0, 0
    CUR_FN resetty,                     cur_resetty,                     0, 0
    CUR_FN resize_term,                 cur_resize_term,                 2, 2
    CUR_FN resizeterm,                  cur_resizeterm,                  2, 2
    CUR_FN savetty,                     cur_savetty,                     0, 0
    CUR_FN set_escdelay,                cur_set_escdelay,                1, 1
    CUR_FN set_tabsize,                 cur_set_tabsize,                 1, 1
    CUR_FN setsyx,                      cur_setsyx,                      2, 2
    CUR_FN termattrs,                   cur_termattrs,                   0, 0
    CUR_FN termname,                    cur_termname,                    0, 0
    CUR_FN tigetflag,                   cur_tigetflag,                   1, 1
    CUR_FN tigetnum,                    cur_tigetnum,                    1, 1
    CUR_FN tigetstr,                    cur_tigetstr,                    1, 1
    CUR_FN tparm,                       cur_tparm,                       1, 10
    CUR_FN typeahead,                   cur_typeahead,                   1, 1
    CUR_FN unctrl,                      cur_unctrl,                      1, 1
    CUR_FN unget_wch,                   cur_unget_wch,                   1, 1
    CUR_FN ungetch,                     cur_ungetch,                     1, 1
    CUR_FN ungetmouse,                  cur_ungetmouse,                  5, 5
    CUR_FN use_default_colors,          cur_use_default_colors,          0, 0
    CUR_FN use_env,                     cur_use_env,                     1, 1
    dq 0, 0, 0, 0

align 8
cur_const_table:
    CUR_CONST ERR, -1
    CUR_CONST OK,  0
    CUR_CONST A_NORMAL,     0x00000000
    CUR_CONST A_CHARTEXT,   0x000000ff
    CUR_CONST A_COLOR,      0x0000ff00
    CUR_CONST A_STANDOUT,   0x00010000
    CUR_CONST A_UNDERLINE,  0x00020000
    CUR_CONST A_REVERSE,    0x00040000
    CUR_CONST A_BLINK,      0x00080000
    CUR_CONST A_DIM,        0x00100000
    CUR_CONST A_BOLD,       0x00200000
    CUR_CONST A_ALTCHARSET, 0x00400000
    CUR_CONST A_INVIS,      0x00800000
    CUR_CONST A_PROTECT,    0x01000000
    CUR_CONST A_HORIZONTAL, 0x02000000
    CUR_CONST A_LEFT,       0x04000000
    CUR_CONST A_LOW,        0x08000000
    CUR_CONST A_RIGHT,      0x10000000
    CUR_CONST A_TOP,        0x20000000
    CUR_CONST A_VERTICAL,   0x40000000
    CUR_CONST A_ITALIC,     0x80000000
    CUR_CONST A_ATTRIBUTES, 0xffffff00
    CUR_CONST COLOR_BLACK,   0
    CUR_CONST COLOR_RED,     1
    CUR_CONST COLOR_GREEN,   2
    CUR_CONST COLOR_YELLOW,  3
    CUR_CONST COLOR_BLUE,    4
    CUR_CONST COLOR_MAGENTA, 5
    CUR_CONST COLOR_CYAN,    6
    CUR_CONST COLOR_WHITE,   7
    CUR_CONST BUTTON1_RELEASED,       0x00000001
    CUR_CONST BUTTON1_PRESSED,        0x00000002
    CUR_CONST BUTTON1_CLICKED,        0x00000004
    CUR_CONST BUTTON1_DOUBLE_CLICKED, 0x00000008
    CUR_CONST BUTTON1_TRIPLE_CLICKED, 0x00000010
    CUR_CONST BUTTON2_RELEASED,       0x00000020
    CUR_CONST BUTTON2_PRESSED,        0x00000040
    CUR_CONST BUTTON2_CLICKED,        0x00000080
    CUR_CONST BUTTON2_DOUBLE_CLICKED, 0x00000100
    CUR_CONST BUTTON2_TRIPLE_CLICKED, 0x00000200
    CUR_CONST BUTTON3_RELEASED,       0x00000400
    CUR_CONST BUTTON3_PRESSED,        0x00000800
    CUR_CONST BUTTON3_CLICKED,        0x00001000
    CUR_CONST BUTTON3_DOUBLE_CLICKED, 0x00002000
    CUR_CONST BUTTON3_TRIPLE_CLICKED, 0x00004000
    CUR_CONST BUTTON4_RELEASED,       0x00008000
    CUR_CONST BUTTON4_PRESSED,        0x00010000
    CUR_CONST BUTTON4_CLICKED,        0x00020000
    CUR_CONST BUTTON4_DOUBLE_CLICKED, 0x00040000
    CUR_CONST BUTTON4_TRIPLE_CLICKED, 0x00080000
    CUR_CONST BUTTON5_RELEASED,       0x00100000
    CUR_CONST BUTTON5_PRESSED,        0x00200000
    CUR_CONST BUTTON5_CLICKED,        0x00400000
    CUR_CONST BUTTON5_DOUBLE_CLICKED, 0x00800000
    CUR_CONST BUTTON5_TRIPLE_CLICKED, 0x01000000
    CUR_CONST BUTTON_CTRL,            0x02000000
    CUR_CONST BUTTON_SHIFT,           0x04000000
    CUR_CONST BUTTON_ALT,             0x08000000
    CUR_CONST ALL_MOUSE_EVENTS,       0x0fffffff
    CUR_CONST REPORT_MOUSE_POSITION,  0x10000000
    CUR_CONST KEY_MIN,    KEY_MIN_VAL
    CUR_CONST KEY_MAX,    KEY_MAX_VAL
    dq 0, 0

align 8
cur_acs_table:
    CUR_ACS ACS_ULCORNER, 'l'
    CUR_ACS ACS_LLCORNER, 'm'
    CUR_ACS ACS_URCORNER, 'k'
    CUR_ACS ACS_LRCORNER, 'j'
    CUR_ACS ACS_LTEE,     't'
    CUR_ACS ACS_RTEE,     'u'
    CUR_ACS ACS_BTEE,     'v'
    CUR_ACS ACS_TTEE,     'w'
    CUR_ACS ACS_HLINE,    'q'
    CUR_ACS ACS_VLINE,    'x'
    CUR_ACS ACS_PLUS,     'n'
    CUR_ACS ACS_S1,       'o'
    CUR_ACS ACS_S9,       's'
    CUR_ACS ACS_DIAMOND,  '`'
    CUR_ACS ACS_CKBOARD,  'a'
    CUR_ACS ACS_DEGREE,   'f'
    CUR_ACS ACS_PLMINUS,  'g'
    CUR_ACS ACS_BULLET,   '~'
    CUR_ACS ACS_LARROW,   ','
    CUR_ACS ACS_RARROW,   '+'
    CUR_ACS ACS_DARROW,   '.'
    CUR_ACS ACS_UARROW,   '-'
    CUR_ACS ACS_BOARD,    'h'
    CUR_ACS ACS_LANTERN,  'i'
    CUR_ACS ACS_BLOCK,    '0'
    CUR_ACS ACS_S3,       'p'
    CUR_ACS ACS_S7,       'r'
    CUR_ACS ACS_LEQUAL,   'y'
    CUR_ACS ACS_GEQUAL,   'z'
    CUR_ACS ACS_PI,       '{'
    CUR_ACS ACS_NEQUAL,   '|'
    CUR_ACS ACS_STERLING, '}'
    CUR_ACS ACS_BSSB,     'l'
    CUR_ACS ACS_SSBB,     'm'
    CUR_ACS ACS_BBSS,     'k'
    CUR_ACS ACS_SBBS,     'j'
    CUR_ACS ACS_SBSS,     'u'
    CUR_ACS ACS_SSSB,     't'
    CUR_ACS ACS_SSBS,     'v'
    CUR_ACS ACS_BSSS,     'w'
    CUR_ACS ACS_BSBS,     'q'
    CUR_ACS ACS_SBSB,     'x'
    CUR_ACS ACS_SSSS,     'n'
    dq 0, 0

section .data
align 8
ncurses_ver_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0, ob_mutex=0
    dq type_type
    dq nv_tname
    dq PyTupleObject_size
    dq structseq_dealloc
    dq structseq_repr
    dq structseq_repr
    dq 0
    dq 0
    dq structseq_getattr
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_TUPLE_SUBCLASS
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq nv_desc                          ; STRUCTSEQ_DESC
