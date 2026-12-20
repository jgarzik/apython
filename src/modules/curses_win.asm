; curses_win.asm - `_curses.window` type and window methods over libncursesw.
;
; Implements `PyCursesWindowObject` (`.encoding` attribute + ~70 methods),
; sharing helpers from `curses.asm`.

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
extern ap_free
extern ap_malloc
extern str_data_cmp
extern ap_strlen
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern bytes_from_data
extern dict_new
extern dict_set_str
extern exc_AttributeError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern nl_langinfo
extern fclose
extern fread
extern fseek
extern ftell
extern none_singleton
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern rewind
extern set_exception
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern tmpfile
extern tuple_new
extern type_stamp_methods
extern type_type

; --- curses.asm ---
extern curses_bytes_or_str
extern curses_ch_arg
extern curses_check_err
extern curses_int_arg
extern curses_raise_err

; --- libncursesw ---
extern box
extern clearok
extern copywin
extern delwin
extern derwin
extern getbegx
extern getbegy
extern getbkgd
extern getcurx
extern getcury
extern getmaxx
extern getmaxy
extern getparx
extern getpary
extern idcok
extern idlok
extern immedok
extern is_linetouched
extern is_wintouched
extern keyname
extern keypad
extern leaveok
extern mvderwin
extern mvwaddch
extern mvwaddnstr
extern mvwaddstr
extern mvwchgat
extern mvwdelch
extern mvwget_wch
extern mvwgetch
extern mvwgetnstr
extern mvwhline
extern mvwin
extern mvwinch
extern mvwinnstr
extern mvwinsch
extern mvwinsnstr
extern mvwinsstr
extern mvwvline
extern nodelay
extern notimeout
extern overlay
extern overwrite
extern pnoutrefresh
extern prefresh
extern putwin
extern redrawwin
extern scrollok
extern stdscr
extern subpad
extern subwin
extern syncok
extern waddch
extern waddnstr
extern waddstr
extern wattroff
extern wattron
extern wattrset
extern wbkgd
extern wbkgdset
extern wborder
extern wchgat
extern wclear
extern wclrtobot
extern wclrtoeol
extern wcursyncup
extern wdelch
extern wdeleteln
extern wechochar
extern wenclose
extern werase
extern wget_wch
extern wgetch
extern wgetnstr
extern whline
extern winch
extern winnstr
extern winsch
extern winsdelln
extern winsertln
extern winsnstr
extern winsstr
extern wmove
extern wnoutrefresh
extern wredrawln
extern wrefresh
extern wresize
extern wscrl
extern wsetscrreg
extern wstandend
extern wstandout
extern wsyncdown
extern wsyncup
extern wtimeout
extern wtouchln
extern wvline

CURSES_WIN_PTR equ PyObject_size        ; +24: WINDOW*
CURSES_WIN_ENC equ PyObject_size + 8    ; +32: PyStrObject* encoding
CURSES_WIN_STD equ PyObject_size + 16   ; +40: qword 1 if stdscr
CURSES_WIN_SZ  equ PyObject_size + 24   ; 48 bytes

ERR_VAL        equ -1
KEY_CODE_YES   equ 0x100                ; ncurses wget_wch keycode indicator

section .bss
alignb 4
cw_inited: resd 1

section .text

;; ============================================================================
;; curses_win_new(rdi = WINDOW*, esi = is_stdscr) -> PyCursesWindowObject* or 0
;; Fails: 0
;; ============================================================================
CWN_PTR   equ 8
CWN_STD   equ 16
CWN_FRAME equ 24                        ; + 1 push = 32, 16-aligned
global curses_win_new
DEF_FUNC curses_win_new, CWN_FRAME
    push rbx
    mov [rbp - CWN_PTR], rdi
    mov [rbp - CWN_STD], rsi
    mov edi, CURSES_WIN_SZ
    call ap_malloc
    test rax, rax
    jz .fail
    mov rbx, rax
    INIT_OBJ_RC rbx
    lea rcx, [rel curses_win_type]
    mov [rbx + PyObject.ob_type], rcx
    mov rax, [rbp - CWN_PTR]
    mov [rbx + CURSES_WIN_PTR], rax
    mov rax, [rbp - CWN_STD]
    mov [rbx + CURSES_WIN_STD], rax
    mov edi, 14                         ; CODESET in glibc <langinfo.h>
    call nl_langinfo wrt ..plt
    test rax, rax
    jz .default_enc
    cmp byte [rax], 0
    je .default_enc
    mov rdi, rax
    jmp .mk_enc
.default_enc:
    CSTRING rdi, "utf-8"
.mk_enc:
    call str_from_cstr_heap
    mov [rbx + CURSES_WIN_ENC], rax
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC curses_win_new

;; ============================================================================
;; cw_dealloc(rdi = PyCursesWindowObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL cw_dealloc, 8
    push rbx
    mov rbx, rdi
    cmp qword [rbx + CURSES_WIN_STD], 0
    jne .skip_del
    mov rdi, [rbx + CURSES_WIN_PTR]
    test rdi, rdi
    jz .skip_del
    cmp rdi, [rel stdscr]
    je .skip_del
    call delwin wrt ..plt
.skip_del:
    mov qword [rbx + CURSES_WIN_PTR], 0
    mov rdi, [rbx + CURSES_WIN_ENC]
    test rdi, rdi
    jz .no_enc
    mov qword [rbx + CURSES_WIN_ENC], 0
    call obj_decref
.no_enc:
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC cw_dealloc

;; ============================================================================
;; cw_getattr(rdi = win, rsi = PyStrObject *name) -> Value or 0
;; Handles `.encoding`; everything else returns 0 so tp_dict methods bind.
;; ============================================================================
DEF_FUNC_LOCAL cw_getattr, 8
    push rbx
    mov rbx, rdi
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "encoding"
    call str_data_cmp
    test eax, eax
    jnz .miss
    mov rax, [rbx + CURSES_WIN_ENC]
    INCREF rax
    pop rbx
    leave
    ret
.miss:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cw_getattr

;; ============================================================================
;; cw_setattr(rdi = win, rsi = PyStrObject *name, rdx = Value) -> rax = 0 or -1
;; Supports setting `.encoding` to a str.
;; Fails: -1
;; ============================================================================
CWS_SELF  equ 8
CWS_VAL   equ 16
CWS_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cw_setattr, CWS_FRAME
    push rbx
    mov [rbp - CWS_SELF], rdi
    mov [rbp - CWS_VAL], rdx
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "encoding"
    call str_data_cmp
    test eax, eax
    jnz .no_attr
    mov rbx, [rbp - CWS_VAL]
    test rbx, rbx
    jz .bad_del
    V_TEST_PTR rbx, rax
    ja .bad_type
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .set_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_type
.set_ok:
    INCREF rbx
    mov rax, [rbp - CWS_SELF]
    mov rdi, [rax + CURSES_WIN_ENC]
    mov [rax + CURSES_WIN_ENC], rbx
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    xor eax, eax
    pop rbx
    leave
    ret
.no_attr:
    FAIL exc_AttributeError_type, "'_curses.window' object has no writable attribute", .fail
.bad_del:
    FAIL exc_TypeError_type, "cannot delete encoding attribute", .fail
.bad_type:
    FAIL exc_TypeError_type, "encoding must be str", .fail
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC cw_setattr

;; ============================================================================
;; Method macros for common window patterns
;; ============================================================================

;; 0-arg window method calling C fn(win) -> ERR/OK -> None
%macro DEF_WIN_VOID0 2                  ; %1=py_name, %2=c_sym
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 0
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + CURSES_WIN_PTR]
    call %2 wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cwm_%1
%endmacro

;; 0-arg window method calling C void fn(win) -> None (wcursyncup, wsyncup, wsyncdown)
%macro DEF_WIN_NORET0 2
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 0
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + CURSES_WIN_PTR]
    call %2 wrt ..plt
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cwm_%1
%endmacro

;; 1-bool window method calling C fn(win, bool) -> ERR/OK -> None
%macro DEF_WIN_BOOL1_VOID 2
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 8
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rbx, [rax + CURSES_WIN_PTR]
    mov rdi, [rdi + ARG1]
    call obj_is_true
    ERR_M1 .fail
    mov rdi, rbx
    mov esi, eax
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
END_FUNC cwm_%1
%endmacro

;; 1-bool window method calling C void fn(win, bool) -> None (idcok, immedok)
%macro DEF_WIN_BOOL1_NORET 2
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 8
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rbx, [rax + CURSES_WIN_PTR]
    mov rdi, [rdi + ARG1]
    call obj_is_true
    ERR_M1 .fail
    mov rdi, rbx
    mov esi, eax
    call %2 wrt ..plt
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
END_FUNC cwm_%1
%endmacro

;; 1-int window method calling C fn(win, int) -> ERR/OK -> None
%macro DEF_WIN_INT1_VOID 2
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 8
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rbx, [rax + CURSES_WIN_PTR]
    mov rdi, [rdi + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov rdi, rbx
    mov esi, eax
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
END_FUNC cwm_%1
%endmacro

;; 2-int window method calling C fn(win, a, b) -> ERR/OK -> None
%macro DEF_WIN_INT2_VOID 2
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 24               ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, rdi
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov edx, eax
    mov esi, dword [rbp - CF_S8]
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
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
END_FUNC cwm_%1
%endmacro

;; 0-arg (y, x) getter calling getY(win) and getX(win)
%macro DEF_WIN_YX 3                     ; %1=py_name, %2=gety_sym, %3=getx_sym
;; cwm_%1(rdi = args, rsi = nargs) -> (y, x) or 0
DEF_FUNC_LOCAL cwm_%1, 24               ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rbx, [rax + CURSES_WIN_PTR]
    mov rdi, rbx
    call %2 wrt ..plt
    movsxd rax, eax
    mov [rbp - CF_S8], rax
    mov rdi, rbx
    call %3 wrt ..plt
    movsxd rax, eax
    mov [rbp - CF_S16], rax
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rdi, [rbp - CF_S8]
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rdi, [rbp - CF_S16]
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
END_FUNC cwm_%1
%endmacro

DEF_WIN_VOID0 clear, wclear
DEF_WIN_VOID0 erase, werase
DEF_WIN_VOID0 clrtobot, wclrtobot
DEF_WIN_VOID0 clrtoeol, wclrtoeol
DEF_WIN_VOID0 deleteln, wdeleteln
DEF_WIN_VOID0 insertln, winsertln
DEF_WIN_VOID0 redrawwin, redrawwin
DEF_WIN_VOID0 standend, wstandend
DEF_WIN_VOID0 standout, wstandout

DEF_WIN_NORET0 cursyncup, wcursyncup
DEF_WIN_NORET0 syncup, wsyncup
DEF_WIN_NORET0 syncdown, wsyncdown

DEF_WIN_BOOL1_VOID clearok, clearok
DEF_WIN_BOOL1_VOID idlok, idlok
DEF_WIN_BOOL1_VOID keypad, keypad
DEF_WIN_BOOL1_VOID leaveok, leaveok
DEF_WIN_BOOL1_VOID nodelay, nodelay
DEF_WIN_BOOL1_VOID notimeout, notimeout
DEF_WIN_BOOL1_VOID scrollok, scrollok
DEF_WIN_BOOL1_VOID syncok, syncok

DEF_WIN_BOOL1_NORET idcok, idcok
DEF_WIN_BOOL1_NORET immedok, immedok

DEF_WIN_INT1_VOID attroff, wattroff
DEF_WIN_INT1_VOID attron, wattron
DEF_WIN_INT1_VOID attrset, wattrset
DEF_WIN_INT1_VOID insdelln, winsdelln

DEF_WIN_INT2_VOID move, wmove
DEF_WIN_INT2_VOID mvwin, mvwin
DEF_WIN_INT2_VOID mvderwin, mvderwin
DEF_WIN_INT2_VOID resize, wresize
DEF_WIN_INT2_VOID setscrreg, wsetscrreg
DEF_WIN_INT2_VOID redrawln, wredrawln

DEF_WIN_YX getyx, getcury, getcurx
DEF_WIN_YX getbegyx, getbegy, getbegx
DEF_WIN_YX getmaxyx, getmaxy, getmaxx
DEF_WIN_YX getparyx, getpary, getparx

;; ============================================================================
;; Specialized window methods
;; ============================================================================

;; cwm_timeout(rdi = args, rsi = nargs) -> None
DEF_FUNC_LOCAL cwm_timeout, 8
    push rbx
    NO_KEYWORDS_RET "timeout() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rbx, [rax + CURSES_WIN_PTR]
    mov rdi, [rdi + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov rdi, rbx
    mov esi, eax
    call wtimeout wrt ..plt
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
END_FUNC cwm_timeout

;; cwm_scroll(rdi = args, rsi = nargs) -> None or 0
;; scroll([lines=1])
DEF_FUNC_LOCAL cwm_scroll, 8
    push rbx
    NO_KEYWORDS_RET "scroll() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rbx, [rax + CURSES_WIN_PTR]
    mov eax, 1
    cmp rsi, 2
    jl .do_call
    mov rdi, [rdi + ARG1]
    call curses_int_arg
    ERR_M1 .fail
.do_call:
    mov rdi, rbx
    mov esi, eax
    call wscrl wrt ..plt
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
END_FUNC cwm_scroll

;; cwm_enclose(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL cwm_enclose, 24          ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "enclose() takes no keyword arguments", .fail
    mov rbx, rdi
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov edx, eax
    mov esi, dword [rbp - CF_S8]
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call wenclose wrt ..plt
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
END_FUNC cwm_enclose

;; cwm_touchwin(rdi = args, rsi = nargs) -> None
DEF_FUNC_LOCAL cwm_touchwin, 0
    NO_KEYWORDS_RET "touchwin() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + CURSES_WIN_PTR]
    push rdi
    sub rsp, 8
    call getmaxy wrt ..plt
    mov edx, eax
    add rsp, 8
    pop rdi
    xor esi, esi
    mov ecx, 1
    call wtouchln wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cwm_touchwin

;; cwm_untouchwin(rdi = args, rsi = nargs) -> None
DEF_FUNC_LOCAL cwm_untouchwin, 0
    NO_KEYWORDS_RET "untouchwin() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + CURSES_WIN_PTR]
    push rdi
    sub rsp, 8
    call getmaxy wrt ..plt
    mov edx, eax
    add rsp, 8
    pop rdi
    xor esi, esi
    xor ecx, ecx
    call wtouchln wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cwm_untouchwin

;; cwm_touchline(rdi = args, rsi = nargs) -> None
;; touchline(start, count [, changed=1])
DEF_FUNC_LOCAL cwm_touchline, 24        ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "touchline() takes no keyword arguments", .fail
    mov rbx, rdi
    mov [rbp - CF_S24], rsi
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
    mov ecx, 1
    cmp qword [rbp - CF_S24], 4
    jl .do_call
    mov rdi, [rbx + ARG3]
    call obj_is_true
    ERR_M1 .fail
    mov ecx, eax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S8]
    mov edx, dword [rbp - CF_S16]
    call wtouchln wrt ..plt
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
END_FUNC cwm_touchline

;; cwm_is_wintouched(rdi = args, rsi = nargs) -> bool
DEF_FUNC_LOCAL cwm_is_wintouched, 0
    NO_KEYWORDS_RET "is_wintouched() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + CURSES_WIN_PTR]
    call is_wintouched wrt ..plt
    test al, al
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
END_FUNC cwm_is_wintouched

;; cwm_is_linetouched(rdi = args, rsi = nargs) -> bool
DEF_FUNC_LOCAL cwm_is_linetouched, 24   ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "is_linetouched() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rbx, [rax + CURSES_WIN_PTR]
    mov rdi, [rdi + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    test rax, rax
    js .err
    mov rdi, rbx
    call getmaxy wrt ..plt
    movsxd rcx, eax
    cmp [rbp - CF_S8], rcx
    jge .err
    mov rdi, rbx
    mov esi, dword [rbp - CF_S8]
    call is_linetouched wrt ..plt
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
.err:
    CSTRING rdi, "is_linetouched() returned ERR"
    call curses_raise_err               ; err: returns 0
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_is_linetouched

;; cwm_getbkgd(rdi = args, rsi = nargs) -> int
DEF_FUNC_LOCAL cwm_getbkgd, 0
    NO_KEYWORDS_RET "getbkgd() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rdi, [rax + CURSES_WIN_PTR]
    call getbkgd wrt ..plt
    mov edi, eax
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cwm_getbkgd

;; cwm_bkgd(rdi = args, rsi = nargs) -> None
;; bkgd(ch [, attr=0])
DEF_FUNC_LOCAL cwm_bkgd, 24             ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "bkgd() takes no keyword arguments", .fail
    mov rbx, rdi
    mov [rbp - CF_S16], rsi
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    cmp qword [rbp - CF_S16], 3
    jl .do_call
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CF_S8], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S8]
    call wbkgd wrt ..plt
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
END_FUNC cwm_bkgd

;; cwm_bkgdset(rdi = args, rsi = nargs) -> None
;; bkgdset(ch [, attr=0])
DEF_FUNC_LOCAL cwm_bkgdset, 24          ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "bkgdset() takes no keyword arguments", .fail
    mov rbx, rdi
    mov [rbp - CF_S16], rsi
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    cmp qword [rbp - CF_S16], 3
    jl .do_call
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CF_S8], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S8]
    call wbkgdset wrt ..plt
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
END_FUNC cwm_bkgdset

;; cwm_box(rdi = args, rsi = nargs) -> None
;; box([verch=0, horch=0])
DEF_FUNC_LOCAL cwm_box, 24              ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "box() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CF_S8], 0
    mov qword [rbp - CF_S16], 0
    cmp rsi, 1
    je .do_call
    cmp rsi, 3
    jne .bad_arity
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S8]
    mov edx, dword [rbp - CF_S16]
    call box wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "box() requires 0 or 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_box

;; cwm_border(rdi = args, rsi = nargs) -> None
;; border([ls, rs, ts, bs, tl, tr, bl, br]) (0..8 optional chtype args)
CBD_ARGS  equ 64                        ; 8 qwords
CBD_FRAME equ 72                        ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL cwm_border, CBD_FRAME
    push rbx
    NO_KEYWORDS_RET "border() takes no keyword arguments", .fail
    mov rbx, rdi
    xor ecx, ecx
.zloop:
    mov qword [rbp - CBD_ARGS + rcx*8], 0
    inc ecx
    cmp ecx, 8
    jl .zloop
    mov ecx, 1
.aloop:
    cmp rcx, rsi
    jge .do_call
    push rsi
    push rcx
    mov rdi, [rbx + rcx*8]
    call curses_ch_arg
    ERR_M1 .pop_fail
    pop rcx
    pop rsi
    mov [rbp - CBD_ARGS + rcx*8 - 8], rax
    inc rcx
    jmp .aloop
.do_call:
    ; wborder(win, ls, rs, ts, bs, tl, tr, bl, br): 6 regs + 3 stack args (pad to 32)
    sub rsp, 32
    mov eax, dword [rbp - CBD_ARGS + 40] ; tr
    mov [rsp], rax
    mov eax, dword [rbp - CBD_ARGS + 48] ; bl
    mov [rsp + 8], rax
    mov eax, dword [rbp - CBD_ARGS + 56] ; br
    mov [rsp + 16], rax
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CBD_ARGS]      ; ls
    mov edx, dword [rbp - CBD_ARGS + 8]  ; rs
    mov ecx, dword [rbp - CBD_ARGS + 16] ; ts
    mov r8d, dword [rbp - CBD_ARGS + 24] ; bs
    mov r9d, dword [rbp - CBD_ARGS + 32] ; tl
    call wborder wrt ..plt
    add rsp, 32
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.pop_fail:
    add rsp, 16
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_border

;; cwm_addch(rdi = args, rsi = nargs) -> None
;; addch([y, x,] ch [, attr]) -> nargs (incl self): 2, 3, 4, 5
CAC_Y     equ 8
CAC_X     equ 16
CAC_CH    equ 24
CAC_USEYX equ 32
CAC_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL cwm_addch, CAC_FRAME
    push rbx
    NO_KEYWORDS_RET "addch() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CAC_USEYX], 0
    cmp rsi, 2
    je .a1
    cmp rsi, 3
    je .a2
    cmp rsi, 4
    je .a3
    cmp rsi, 5
    je .a4
    FAIL exc_TypeError_type, "addch() requires 1 to 4 arguments", .fail
.a1:
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CAC_CH], rax
    jmp .do_call
.a2:
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CAC_CH], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CAC_CH], rax
    jmp .do_call
.a3:
    mov qword [rbp - CAC_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CAC_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CAC_X], rax
    mov rdi, [rbx + ARG3]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CAC_CH], rax
    jmp .do_call
.a4:
    mov qword [rbp - CAC_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CAC_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CAC_X], rax
    mov rdi, [rbx + ARG3]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CAC_CH], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CAC_CH], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CAC_USEYX], 0
    je .no_yx
    mov esi, dword [rbp - CAC_Y]
    mov edx, dword [rbp - CAC_X]
    mov ecx, dword [rbp - CAC_CH]
    call mvwaddch wrt ..plt
    jmp .chk
.no_yx:
    mov esi, dword [rbp - CAC_CH]
    call waddch wrt ..plt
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
END_FUNC cwm_addch

;; cwm_echochar(rdi = args, rsi = nargs) -> None
;; echochar(ch [, attr])
DEF_FUNC_LOCAL cwm_echochar, 24         ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "echochar() takes no keyword arguments", .fail
    mov rbx, rdi
    mov [rbp - CF_S16], rsi
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    ; echochar only accepts single-byte characters (not multi-byte Unicode str)
    mov rdi, [rbx + ARG1]
    V_TEST_PTR rdi, rax
    ja .chk_attr
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .chk_str_len
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .chk_attr
.chk_str_len:
    cmp qword [rdi + PyStrObject.ob_size], 1
    ja .ch_overflow
.chk_attr:
    cmp qword [rbp - CF_S16], 3
    jl .do_call
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CF_S8], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S8]
    call wechochar wrt ..plt
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.ch_overflow:
    FAIL exc_OverflowError_type, "character argument out of range", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_echochar

;; cwm_insch(rdi = args, rsi = nargs) -> None
;; insch([y, x,] ch [, attr])
CIC2_Y     equ 8
CIC2_X     equ 16
CIC2_CH    equ 24
CIC2_USEYX equ 32
CIC2_FRAME equ 40                       ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL cwm_insch, CIC2_FRAME
    push rbx
    NO_KEYWORDS_RET "insch() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CIC2_USEYX], 0
    cmp rsi, 2
    je .a1
    cmp rsi, 3
    je .a2
    cmp rsi, 4
    je .a3
    cmp rsi, 5
    je .a4
    FAIL exc_TypeError_type, "insch() requires 1 to 4 arguments", .fail
.a1:
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CIC2_CH], rax
    jmp .do_call
.a2:
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CIC2_CH], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CIC2_CH], rax
    jmp .do_call
.a3:
    mov qword [rbp - CIC2_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CIC2_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CIC2_X], rax
    mov rdi, [rbx + ARG3]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CIC2_CH], rax
    jmp .do_call
.a4:
    mov qword [rbp - CIC2_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CIC2_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CIC2_X], rax
    mov rdi, [rbx + ARG3]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CIC2_CH], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CIC2_CH], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CIC2_USEYX], 0
    je .no_yx
    mov esi, dword [rbp - CIC2_Y]
    mov edx, dword [rbp - CIC2_X]
    mov ecx, dword [rbp - CIC2_CH]
    call mvwinsch wrt ..plt
    jmp .chk
.no_yx:
    mov esi, dword [rbp - CIC2_CH]
    call winsch wrt ..plt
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
END_FUNC cwm_insch

;; Helper macro for addstr / insstr: fn([y, x,] str [, attr])
%macro DEF_WIN_STR 3                    ; %1=py_name, %2=w_sym, %3=mvw_sym
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 56               ; + 1 push = 64, 16-aligned
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CF_S32], 0             ; use_yx
    mov qword [rbp - CF_S40], 0             ; use_attr
    mov qword [rbp - CF_S48], 0             ; attr
    cmp rsi, 2
    je .a1
    cmp rsi, 3
    je .a2
    cmp rsi, 4
    je .a3
    cmp rsi, 5
    je .a4
    FAIL exc_TypeError_type, "%1() requires 1 to 4 arguments", .fail
.a1:
    mov rdi, [rbx + ARG1]
    call curses_bytes_or_str
    ERR_NULL .fail
    mov [rbp - CF_S24], rax
    jmp .do_call
.a2:
    mov rdi, [rbx + ARG1]
    call curses_bytes_or_str
    ERR_NULL .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S48], rax
    mov qword [rbp - CF_S40], 1
    jmp .do_call
.a3:
    mov qword [rbp - CF_S32], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
    mov rdi, [rbx + ARG3]
    call curses_bytes_or_str
    ERR_NULL .fail
    mov [rbp - CF_S24], rax
    jmp .do_call
.a4:
    mov qword [rbp - CF_S32], 1
    mov qword [rbp - CF_S40], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
    mov rdi, [rbx + ARG3]
    call curses_bytes_or_str
    ERR_NULL .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S48], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CF_S40], 0
    je .no_attr_on
    mov esi, dword [rbp - CF_S48]
    call wattron wrt ..plt
.no_attr_on:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CF_S32], 0
    je .no_yx
    mov esi, dword [rbp - CF_S8]
    mov edx, dword [rbp - CF_S16]
    mov rcx, [rbp - CF_S24]
    call %3 wrt ..plt
    jmp .after_call
.no_yx:
    mov rsi, [rbp - CF_S24]
    call %2 wrt ..plt
.after_call:
    mov [rbp - CF_S56], rax
    cmp qword [rbp - CF_S40], 0
    je .chk
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S48]
    call wattroff wrt ..plt
.chk:
    mov edi, dword [rbp - CF_S56]
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_%1
%endmacro

DEF_WIN_STR addstr, waddstr, mvwaddstr
DEF_WIN_STR insstr, winsstr, mvwinsstr

;; Helper macro for addnstr / insnstr: fn([y, x,] str, n [, attr])
%macro DEF_WIN_NSTR 3                   ; %1=py_name, %2=w_sym, %3=mvw_sym
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 72               ; + 1 push = 80, 16-aligned
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CF_S40], 0             ; use_yx
    mov qword [rbp - CF_S48], 0             ; use_attr
    mov qword [rbp - CF_S56], 0             ; attr
    cmp rsi, 3
    je .a2
    cmp rsi, 4
    je .a3
    cmp rsi, 5
    je .a4
    cmp rsi, 6
    je .a5
    FAIL exc_TypeError_type, "%1() requires 2 to 5 arguments", .fail
.a2:
    mov rdi, [rbx + ARG1]
    call curses_bytes_or_str
    ERR_NULL .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    jmp .do_call
.a3:
    mov qword [rbp - CF_S48], 1
    mov rdi, [rbx + ARG1]
    call curses_bytes_or_str
    ERR_NULL .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S56], rax
    jmp .do_call
.a4:
    mov qword [rbp - CF_S40], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
    mov rdi, [rbx + ARG3]
    call curses_bytes_or_str
    ERR_NULL .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    jmp .do_call
.a5:
    mov qword [rbp - CF_S40], 1
    mov qword [rbp - CF_S48], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
    mov rdi, [rbx + ARG3]
    call curses_bytes_or_str
    ERR_NULL .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    mov rdi, [rbx + ARG5]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S56], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CF_S48], 0
    je .no_attr_on
    mov esi, dword [rbp - CF_S56]
    call wattron wrt ..plt
.no_attr_on:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CF_S40], 0
    je .no_yx
    mov esi, dword [rbp - CF_S8]
    mov edx, dword [rbp - CF_S16]
    mov rcx, [rbp - CF_S24]
    mov r8d, dword [rbp - CF_S32]
    call %3 wrt ..plt
    jmp .after_call
.no_yx:
    mov rsi, [rbp - CF_S24]
    mov edx, dword [rbp - CF_S32]
    call %2 wrt ..plt
.after_call:
    mov [rbp - CF_S64], rax
    cmp qword [rbp - CF_S48], 0
    je .chk
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S56]
    call wattroff wrt ..plt
.chk:
    mov edi, dword [rbp - CF_S64]
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_%1
%endmacro

DEF_WIN_NSTR addnstr, waddnstr, mvwaddnstr
DEF_WIN_NSTR insnstr, winsnstr, mvwinsnstr

;; Helper macro for hline / vline: fn([y, x,] ch, n [, attr])
%macro DEF_WIN_LINE 3
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 56               ; + 1 push = 64, 16-aligned
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CF_S40], 0             ; use_yx
    cmp rsi, 3
    je .a2
    cmp rsi, 4
    je .a3
    cmp rsi, 5
    je .a4
    cmp rsi, 6
    je .a5
    FAIL exc_TypeError_type, "%1() requires 2 to 5 arguments", .fail
.a2:
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    jmp .do_call
.a3:
    mov rdi, [rbx + ARG1]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CF_S24], rax
    jmp .do_call
.a4:
    mov qword [rbp - CF_S40], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
    mov rdi, [rbx + ARG3]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    jmp .do_call
.a5:
    mov qword [rbp - CF_S40], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
    mov rdi, [rbx + ARG3]
    call curses_ch_arg
    ERR_M1 .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    mov rdi, [rbx + ARG5]
    call curses_int_arg
    ERR_M1 .fail
    or [rbp - CF_S24], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CF_S40], 0
    je .no_yx
    mov esi, dword [rbp - CF_S8]
    mov edx, dword [rbp - CF_S16]
    mov ecx, dword [rbp - CF_S24]
    mov r8d, dword [rbp - CF_S32]
    call %3 wrt ..plt
    jmp .chk
.no_yx:
    mov esi, dword [rbp - CF_S24]
    mov edx, dword [rbp - CF_S32]
    call %2 wrt ..plt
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
END_FUNC cwm_%1
%endmacro

DEF_WIN_LINE hline, whline, mvwhline
DEF_WIN_LINE vline, wvline, mvwvline

;; cwm_chgat(rdi = args, rsi = nargs) -> None
;; chgat([y, x,] [num=-1,] attr)
CGA_Y     equ 8
CGA_X     equ 16
CGA_NUM   equ 24
CGA_ATTR  equ 32
CGA_USEYX equ 40
CGA_FRAME equ 56                        ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL cwm_chgat, CGA_FRAME
    push rbx
    NO_KEYWORDS_RET "chgat() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CGA_USEYX], 0
    mov qword [rbp - CGA_NUM], -1
    cmp rsi, 2
    je .a1
    cmp rsi, 3
    je .a2
    cmp rsi, 4
    je .a3
    cmp rsi, 5
    je .a4
    FAIL exc_TypeError_type, "chgat() requires 1 to 4 arguments", .fail
.a1:
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_ATTR], rax
    jmp .do_call
.a2:
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_NUM], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_ATTR], rax
    jmp .do_call
.a3:
    mov qword [rbp - CGA_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_X], rax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_ATTR], rax
    jmp .do_call
.a4:
    mov qword [rbp - CGA_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_X], rax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_NUM], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGA_ATTR], rax
.do_call:
    ; color = (attr & A_COLOR) >> 8
    mov eax, dword [rbp - CGA_ATTR]
    mov r8d, eax
    and r8d, 0xFF00
    shr r8d, 8
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CGA_USEYX], 0
    je .no_yx
    ; mvwchgat(win, y, x, n, attr, color, NULL) -> 6 regs + 1 stack arg (16B pad)
    sub rsp, 16
    mov qword [rsp], 0
    mov esi, dword [rbp - CGA_Y]
    mov edx, dword [rbp - CGA_X]
    mov ecx, dword [rbp - CGA_NUM]
    mov r9d, r8d
    mov r8d, dword [rbp - CGA_ATTR]
    call mvwchgat wrt ..plt
    add rsp, 16
    jmp .chk
.no_yx:
    mov esi, dword [rbp - CGA_NUM]
    mov edx, dword [rbp - CGA_ATTR]
    mov ecx, r8d
    xor r8d, r8d
    call wchgat wrt ..plt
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
END_FUNC cwm_chgat

;; cwm_delch(rdi = args, rsi = nargs) -> None
;; delch([y, x])
DEF_FUNC_LOCAL cwm_delch, 24            ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "delch() takes no keyword arguments", .fail
    mov rbx, rdi
    cmp rsi, 1
    je .no_yx
    cmp rsi, 3
    jne .bad_arity
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov edx, eax
    mov esi, dword [rbp - CF_S8]
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call mvwdelch wrt ..plt
    jmp .chk
.no_yx:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call wdelch wrt ..plt
.chk:
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "delch() requires 0 or 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_delch

;; cwm_inch(rdi = args, rsi = nargs) -> int (chtype)
;; inch([y, x])
DEF_FUNC_LOCAL cwm_inch, 24             ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "inch() takes no keyword arguments", .fail
    mov rbx, rdi
    cmp rsi, 1
    je .no_yx
    cmp rsi, 3
    jne .bad_arity
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov edx, eax
    mov esi, dword [rbp - CF_S8]
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call mvwinch wrt ..plt
    jmp .ret_ch
.no_yx:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call winch wrt ..plt
.ret_ch:
    mov edi, eax                        ; unsigned uint32 chtype
    call val_from_i64
    pop rbx
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "inch() requires 0 or 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_inch

;; cwm_getch(rdi = args, rsi = nargs) -> int
;; getch([y, x])
DEF_FUNC_LOCAL cwm_getch, 24            ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "getch() takes no keyword arguments", .fail
    mov rbx, rdi
    cmp rsi, 1
    je .no_yx
    cmp rsi, 3
    jne .bad_arity
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov edx, eax
    mov esi, dword [rbp - CF_S8]
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call mvwgetch wrt ..plt
    jmp .ret_int
.no_yx:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call wgetch wrt ..plt
.ret_int:
    movsxd rdi, eax
    call val_from_i64
    pop rbx
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "getch() requires 0 or 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_getch

;; cwm_get_wch(rdi = args, rsi = nargs) -> str or int or 0
;; get_wch([y, x])
CGWC_Y     equ 8
CGWC_WCH   equ 16
CGWC_BUF   equ 24
CGWC_FRAME equ 24                       ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cwm_get_wch, CGWC_FRAME
    push rbx
    NO_KEYWORDS_RET "get_wch() takes no keyword arguments", .fail
    mov rbx, rdi
    mov dword [rbp - CGWC_WCH], 0
    cmp rsi, 1
    je .no_yx
    cmp rsi, 3
    jne .bad_arity
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGWC_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov edx, eax
    mov esi, dword [rbp - CGWC_Y]
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    lea rcx, [rbp - CGWC_WCH]
    call mvwget_wch wrt ..plt
    jmp .check_rc
.no_yx:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    lea rsi, [rbp - CGWC_WCH]
    call wget_wch wrt ..plt
.check_rc:
    cmp eax, ERR_VAL
    je .no_input
    cmp eax, KEY_CODE_YES
    je .ret_keycode
    ; Normal character: encode wchar_t (UTF-32) to 1..4 byte UTF-8 str
    mov eax, dword [rbp - CGWC_WCH]
    lea rdi, [rbp - CGWC_BUF]
    cmp eax, 0x80
    jb .u1
    cmp eax, 0x800
    jb .u2
    cmp eax, 0x10000
    jb .u3
    mov edx, eax
    shr edx, 18
    or edx, 0xF0
    mov byte [rdi], dl
    mov edx, eax
    shr edx, 12
    and edx, 0x3F
    or edx, 0x80
    mov byte [rdi + 1], dl
    mov edx, eax
    shr edx, 6
    and edx, 0x3F
    or edx, 0x80
    mov byte [rdi + 2], dl
    and eax, 0x3F
    or eax, 0x80
    mov byte [rdi + 3], al
    mov esi, 4
    jmp .mk_str
.u3:
    mov edx, eax
    shr edx, 12
    or edx, 0xE0
    mov byte [rdi], dl
    mov edx, eax
    shr edx, 6
    and edx, 0x3F
    or edx, 0x80
    mov byte [rdi + 1], dl
    and eax, 0x3F
    or eax, 0x80
    mov byte [rdi + 2], al
    mov esi, 3
    jmp .mk_str
.u2:
    mov edx, eax
    shr edx, 6
    or edx, 0xC0
    mov byte [rdi], dl
    and eax, 0x3F
    or eax, 0x80
    mov byte [rdi + 1], al
    mov esi, 2
    jmp .mk_str
.u1:
    mov byte [rdi], al
    mov esi, 1
.mk_str:
    call str_new_heap
    pop rbx
    leave
    ret
.ret_keycode:
    movsxd rdi, dword [rbp - CGWC_WCH]
    call val_from_i64
    pop rbx
    leave
    ret
.no_input:
    CSTRING rdi, "no input"
    call curses_raise_err               ; err: returns 0
    pop rbx
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "get_wch() requires 0 or 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_get_wch

;; cwm_getkey(rdi = args, rsi = nargs) -> str or 0
;; getkey([y, x])
DEF_FUNC_LOCAL cwm_getkey, 24           ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "getkey() takes no keyword arguments", .fail
    mov rbx, rdi
    cmp rsi, 1
    je .no_yx
    cmp rsi, 3
    jne .bad_arity
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov edx, eax
    mov esi, dword [rbp - CF_S8]
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call mvwgetch wrt ..plt
    jmp .got
.no_yx:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call wgetch wrt ..plt
.got:
    cmp eax, ERR_VAL
    je .no_input
    cmp eax, 255
    ja .use_keyname
    mov byte [rbp - CF_S16], al
    lea rdi, [rbp - CF_S16]
    mov esi, 1
    call str_new_heap
    pop rbx
    leave
    ret
.use_keyname:
    mov edi, eax
    call keyname wrt ..plt
    test rax, rax
    jz .empty_key
    mov rdi, rax
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.empty_key:
    CSTRING rdi, ""
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.no_input:
    CSTRING rdi, "no input"
    call curses_raise_err               ; err: returns 0
    pop rbx
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "getkey() requires 0 or 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_getkey

;; cwm_getstr(rdi = args, rsi = nargs) -> bytes or 0
;; getstr([y, x,] [n=1023])
CGS_Y     equ 8
CGS_X     equ 16
CGS_N     equ 24
CGS_USEYX equ 32
CGS_BUF   equ 1072                      ; 1024-byte buffer
CGS_FRAME equ 1080                      ; + 1 push = 1088, 16-aligned
DEF_FUNC_LOCAL cwm_getstr, CGS_FRAME
    push rbx
    NO_KEYWORDS_RET "getstr() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CGS_USEYX], 0
    mov qword [rbp - CGS_N], 1023
    cmp rsi, 1
    je .do_call
    cmp rsi, 2
    je .a1
    cmp rsi, 3
    je .a2
    cmp rsi, 4
    je .a3
    FAIL exc_TypeError_type, "getstr() takes at most 3 arguments", .fail
.a1:
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_N], rax
    jmp .do_call
.a2:
    mov qword [rbp - CGS_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_X], rax
    jmp .do_call
.a3:
    mov qword [rbp - CGS_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_X], rax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_N], rax
.do_call:
    mov rax, [rbp - CGS_N]
    test rax, rax
    js .neg_n
    cmp rax, 1023
    jle .n_ok
    mov eax, 1023
.n_ok:
    mov [rbp - CGS_N], rax
    mov byte [rbp - CGS_BUF], 0
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CGS_USEYX], 0
    je .no_yx
    mov esi, dword [rbp - CGS_Y]
    mov edx, dword [rbp - CGS_X]
    lea rcx, [rbp - CGS_BUF]
    mov r8d, dword [rbp - CGS_N]
    call mvwgetnstr wrt ..plt
    jmp .done_call
.no_yx:
    lea rsi, [rbp - CGS_BUF]
    mov edx, dword [rbp - CGS_N]
    call wgetnstr wrt ..plt
.done_call:
    cmp eax, ERR_VAL
    je .empty
    lea rdi, [rbp - CGS_BUF]
    call ap_strlen
    lea rdi, [rbp - CGS_BUF]
    mov rsi, rax
    call bytes_from_data
    pop rbx
    leave
    ret
.empty:
    lea rdi, [rbp - CGS_BUF]
    xor esi, esi
    call bytes_from_data
    pop rbx
    leave
    ret
.neg_n:
    FAIL exc_ValueError_type, "n must be non-negative", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_getstr

;; cwm_instr(rdi = args, rsi = nargs) -> bytes or 0
;; instr([y, x,] [n=1023])
DEF_FUNC_LOCAL cwm_instr, CGS_FRAME
    push rbx
    NO_KEYWORDS_RET "instr() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - CGS_USEYX], 0
    mov qword [rbp - CGS_N], 1023
    cmp rsi, 1
    je .do_call
    cmp rsi, 2
    je .a1
    cmp rsi, 3
    je .a2
    cmp rsi, 4
    je .a3
    FAIL exc_TypeError_type, "instr() takes at most 3 arguments", .fail
.a1:
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_N], rax
    jmp .do_call
.a2:
    mov qword [rbp - CGS_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_X], rax
    jmp .do_call
.a3:
    mov qword [rbp - CGS_USEYX], 1
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_Y], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_X], rax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CGS_N], rax
.do_call:
    mov rax, [rbp - CGS_N]
    test rax, rax
    js .neg_n
    cmp rax, 1023
    jle .n_ok
    mov eax, 1023
.n_ok:
    mov [rbp - CGS_N], rax
    mov byte [rbp - CGS_BUF], 0
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    cmp qword [rbp - CGS_USEYX], 0
    je .no_yx
    mov esi, dword [rbp - CGS_Y]
    mov edx, dword [rbp - CGS_X]
    lea rcx, [rbp - CGS_BUF]
    mov r8d, dword [rbp - CGS_N]
    call mvwinnstr wrt ..plt
    jmp .done_call
.no_yx:
    lea rsi, [rbp - CGS_BUF]
    mov edx, dword [rbp - CGS_N]
    call winnstr wrt ..plt
.done_call:
    cmp eax, ERR_VAL
    je .empty
    lea rdi, [rbp - CGS_BUF]
    movsxd rsi, eax
    call bytes_from_data
    pop rbx
    leave
    ret
.empty:
    lea rdi, [rbp - CGS_BUF]
    xor esi, esi
    call bytes_from_data
    pop rbx
    leave
    ret
.neg_n:
    FAIL exc_ValueError_type, "n must be non-negative", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_instr

;; Helper macro for refresh / noutrefresh (0 args for normal win, 6 args for pad)
%macro DEF_WIN_REFRESH 3                ; %1=py_name, %2=w_sym, %3=p_sym
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 56               ; + 1 push = 64, 16-aligned
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, rdi
    cmp rsi, 1
    je .plain
    cmp rsi, 7
    jne .bad_arity
    ; 6 int args: pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol
    mov ecx, 1
.aloop:
    cmp ecx, 7
    jge .do_pad
    push rcx
    sub rsp, 8
    mov rdi, [rbx + rcx*8]
    call curses_int_arg
    ERR_M1 .pop_fail
    add rsp, 8
    pop rcx
    mov [rbp - CF_S48 + rcx*8 - 8], rax
    inc ecx
    jmp .aloop
.do_pad:
    ; prefresh(pad, pminr, pminc, sminr, sminc, smaxr, smaxc) -> 6 regs + 1 stack
    sub rsp, 16
    mov eax, dword [rbp - CF_S8]
    mov [rsp], rax
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S48]
    mov edx, dword [rbp - CF_S40]
    mov ecx, dword [rbp - CF_S32]
    mov r8d, dword [rbp - CF_S24]
    mov r9d, dword [rbp - CF_S16]
    call %3 wrt ..plt
    add rsp, 16
    jmp .chk
.plain:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    call %2 wrt ..plt
.chk:
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.pop_fail:
    add rsp, 16
    jmp .fail
.bad_arity:
    FAIL exc_TypeError_type, "%1() requires 0 or 6 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_%1
%endmacro

DEF_WIN_REFRESH refresh, wrefresh, prefresh
DEF_WIN_REFRESH noutrefresh, wnoutrefresh, pnoutrefresh

;; Helper macro for subwin / derwin / subpad: ([nlines, ncols,] begin_y, begin_x)
%macro DEF_WIN_SUB 2                    ; %1=py_name, %2=c_sym
;; cwm_%1(rdi = args, rsi = nargs) -> window or 0
DEF_FUNC_LOCAL cwm_%1, 40               ; + 1 push = 48, 16-aligned
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, rdi
    cmp rsi, 3
    je .a2
    cmp rsi, 5
    je .a4
    FAIL exc_TypeError_type, "%1() requires 2 or 4 arguments", .fail
.a2:
    mov qword [rbp - CF_S8], 0
    mov qword [rbp - CF_S16], 0
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
    jmp .do_call
.a4:
    mov rdi, [rbx + ARG1]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S8], rax
    mov rdi, [rbx + ARG2]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S16], rax
    mov rdi, [rbx + ARG3]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S24], rax
    mov rdi, [rbx + ARG4]
    call curses_int_arg
    ERR_M1 .fail
    mov [rbp - CF_S32], rax
.do_call:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov esi, dword [rbp - CF_S8]
    mov edx, dword [rbp - CF_S16]
    mov ecx, dword [rbp - CF_S24]
    mov r8d, dword [rbp - CF_S32]
    call %2 wrt ..plt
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
END_FUNC cwm_%1
%endmacro

DEF_WIN_SUB subwin, subwin
DEF_WIN_SUB derwin, derwin
DEF_WIN_SUB subpad, subpad

;; Helper macro for overlay / overwrite: (destwin [, sminrow, smincol, dminrow, dmincol, dmaxrow, dmaxcol])
%macro DEF_WIN_COPY 3                   ; %1=py_name, %2=c_sym, %3=overlay_flag (1 or 0)
;; cwm_%1(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL cwm_%1, 56               ; + 1 push = 64, 16-aligned
    push rbx
    NO_KEYWORDS_RET "%1() takes no keyword arguments", .fail
    mov rbx, rdi
    ; Validate destwin is a _curses.window
    mov rax, [rbx + ARG1]
    V_TEST_PTR rax, rcx
    ja .bad_win
    lea rcx, [rel curses_win_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .bad_win
    cmp rsi, 2
    je .simple
    cmp rsi, 8
    jne .bad_arity
    mov ecx, 2
.aloop:
    cmp ecx, 8
    jge .do_copywin
    push rcx
    sub rsp, 8
    mov rdi, [rbx + rcx*8]
    call curses_int_arg
    ERR_M1 .pop_fail
    add rsp, 8
    pop rcx
    mov [rbp - CF_S48 + rcx*8 - 16], rax
    inc ecx
    jmp .aloop
.do_copywin:
    ; copywin(src, dst, sminr, sminc, dminr, dminc, dmaxr, dmaxc, overlay)
    ; 6 regs + 3 stack args (pad to 32)
    sub rsp, 32
    mov eax, dword [rbp - CF_S16]           ; dmaxr
    mov [rsp], rax
    mov eax, dword [rbp - CF_S8]            ; dmaxc
    mov [rsp + 8], rax
    mov qword [rsp + 16], %3            ; overlay flag
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov rax, [rbx + ARG1]
    mov rsi, [rax + CURSES_WIN_PTR]
    mov edx, dword [rbp - CF_S48]           ; sminr
    mov ecx, dword [rbp - CF_S40]           ; sminc
    mov r8d, dword [rbp - CF_S32]           ; dminr
    mov r9d, dword [rbp - CF_S24]           ; dminc
    call copywin wrt ..plt
    add rsp, 32
    jmp .chk
.simple:
    mov rax, [rbx]
    mov rdi, [rax + CURSES_WIN_PTR]
    mov rax, [rbx + ARG1]
    mov rsi, [rax + CURSES_WIN_PTR]
    call %2 wrt ..plt
.chk:
    mov edi, eax
    call curses_check_err               ; err: returned directly
    pop rbx
    leave
    ret
.pop_fail:
    add rsp, 16
    jmp .fail
.bad_win:
    FAIL exc_TypeError_type, "argument 1 must be a curses window", .fail
.bad_arity:
    FAIL exc_TypeError_type, "%1() requires 1 or 7 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_%1
%endmacro

DEF_WIN_COPY overlay, overlay, 1
DEF_WIN_COPY overwrite, overwrite, 0

;; cwm_putwin(rdi = args, rsi = nargs) -> None or 0
;; Writes window state via tmpfile() -> putwin(win, fp) -> file.write(bytes).
CPW_FILE  equ 8
CPW_FP    equ 16
CPW_LEN   equ 24
CPW_BUF   equ 32
CPW_BYTES equ 40
CPW_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL cwm_putwin, CPW_FRAME
    push rbx
    NO_KEYWORDS_RET "putwin() takes no keyword arguments", .fail
    mov rbx, [rdi]                      ; self win
    mov rax, [rdi + ARG1]
    mov [rbp - CPW_FILE], rax

    call tmpfile wrt ..plt
    test rax, rax
    jz .pw_err
    mov [rbp - CPW_FP], rax
    mov rdi, [rbx + CURSES_WIN_PTR]
    mov rsi, rax
    call putwin wrt ..plt
    cmp eax, ERR_VAL
    je .close_err
    mov rdi, [rbp - CPW_FP]
    xor esi, esi
    mov edx, 2                          ; SEEK_END
    call fseek wrt ..plt
    mov rdi, [rbp - CPW_FP]
    call ftell wrt ..plt
    mov [rbp - CPW_LEN], rax
    mov rdi, [rbp - CPW_FP]
    call rewind wrt ..plt
    mov rdi, [rbp - CPW_LEN]
    test rdi, rdi
    jnz .alloc_buf
    mov edi, 1
.alloc_buf:
    call ap_malloc
    test rax, rax
    jz .close_fail
    mov [rbp - CPW_BUF], rax
    mov rdi, rax
    mov esi, 1
    mov rdx, [rbp - CPW_LEN]
    mov rcx, [rbp - CPW_FP]
    call fread wrt ..plt
    mov rdi, [rbp - CPW_FP]
    call fclose wrt ..plt
    mov rdi, [rbp - CPW_BUF]
    mov rsi, [rbp - CPW_LEN]
    call bytes_from_data
    mov [rbp - CPW_BYTES], rax
    mov rdi, [rbp - CPW_BUF]
    call ap_free
    cmp qword [rbp - CPW_BYTES], 0
    jz .fail

    ; Call file.write(bytes)
    CSTRING rdi, "write"
    call str_from_cstr_heap
    test rax, rax
    jz .drop_bytes
    push rax
    sub rsp, 8
    mov rdi, [rbp - CPW_FILE]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref
    test rbx, rbx
    jz .bad_file
    sub rsp, 16
    mov rax, [rbp - CPW_BYTES]
    mov [rsp], rax
    mov rdi, rbx
    mov rsi, rsp
    mov edx, 1
    call obj_call_n                     ; err: checked via test rax, rax below
    add rsp, 16
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rdi, [rbp - CPW_BYTES]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail
    DECREF_V rax, rcx
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.bad_file:
    mov rdi, [rbp - CPW_BYTES]
    call obj_decref
    FAIL exc_TypeError_type, "putwin() argument must be a binary file object", .fail
.drop_bytes:
    mov rdi, [rbp - CPW_BYTES]
    call obj_decref
    jmp .fail
.close_err:
    mov rdi, [rbp - CPW_FP]
    call fclose wrt ..plt
.pw_err:
    CSTRING rdi, "putwin() returned ERR"
    call curses_raise_err               ; err: returns 0
    jmp .fail
.close_fail:
    mov rdi, [rbp - CPW_FP]
    call fclose wrt ..plt
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC cwm_putwin

;; ============================================================================
;; curses_win_init_type() -> void
;; Populates curses_win_type.tp_dict once.
;; ============================================================================
CWI_KEY   equ 8
CWI_VAL   equ 16
CWI_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global curses_win_init_type
DEF_FUNC curses_win_init_type, CWI_FRAME
    push rbx
    push r12
    cmp dword [rel cw_inited], 0
    jne .done
    call dict_new
    test rax, rax
    jz .done
    mov r12, rax

    lea rbx, [rel cw_method_table]
.loop:
    mov rsi, [rbx]
    test rsi, rsi
    jz .finish
    mov rdi, [rbx + 8]
    mov edx, dword [rbx + 16]
    mov ecx, dword [rbx + 24]
    call builtin_func_new_checked
    mov [rbp - CWI_VAL], rax
    mov rdi, [rbx]
    call str_from_cstr_heap
    mov [rbp - CWI_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CWI_VAL]
    call dict_set_str
    mov rdi, [rbp - CWI_KEY]
    call obj_decref
    mov rdi, [rbp - CWI_VAL]
    call obj_decref
    add rbx, 32
    jmp .loop

.finish:
    lea rax, [rel curses_win_type]
    mov [rax + PyTypeObject.tp_dict], r12
    mov rdi, r12
    CSTRING rsi, "encoding"
    lea rdx, [rel cw_getattr]
    lea rcx, [rel cw_setattr]
    extern dict_add_getattr_rw
    call dict_add_getattr_rw
    lea rdi, [rel curses_win_type]
    call type_stamp_methods
    mov dword [rel cw_inited], 1
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC curses_win_init_type

%macro WIN_M 4                          ; name, impl, min_incl_self, max_incl_self
    %defstr %%s %1
    [section .rodata.cwnames]
    %%n: db %%s, 0
    __?SECT?__
    dq %%n, %2, %3, %4
%endmacro

section .rodata
cw_tname: db "_curses.window", 0

align 8
cw_method_table:
    WIN_M addch,          cwm_addch,          2, 5
    WIN_M addnstr,        cwm_addnstr,        3, 6
    WIN_M addstr,         cwm_addstr,         2, 5
    WIN_M attroff,        cwm_attroff,        2, 2
    WIN_M attron,         cwm_attron,         2, 2
    WIN_M attrset,        cwm_attrset,        2, 2
    WIN_M bkgd,           cwm_bkgd,           2, 3
    WIN_M bkgdset,        cwm_bkgdset,        2, 3
    WIN_M border,         cwm_border,         1, 9
    WIN_M box,            cwm_box,            1, 3
    WIN_M chgat,          cwm_chgat,          2, 5
    WIN_M clear,          cwm_clear,          1, 1
    WIN_M clearok,        cwm_clearok,        2, 2
    WIN_M clrtobot,       cwm_clrtobot,       1, 1
    WIN_M clrtoeol,       cwm_clrtoeol,       1, 1
    WIN_M cursyncup,      cwm_cursyncup,      1, 1
    WIN_M delch,          cwm_delch,          1, 3
    WIN_M deleteln,       cwm_deleteln,       1, 1
    WIN_M derwin,         cwm_derwin,         3, 5
    WIN_M echochar,       cwm_echochar,       2, 3
    WIN_M enclose,        cwm_enclose,        3, 3
    WIN_M erase,          cwm_erase,          1, 1
    WIN_M get_wch,        cwm_get_wch,        1, 3
    WIN_M getbegyx,       cwm_getbegyx,       1, 1
    WIN_M getbkgd,        cwm_getbkgd,        1, 1
    WIN_M getch,          cwm_getch,          1, 3
    WIN_M getkey,         cwm_getkey,         1, 3
    WIN_M getmaxyx,       cwm_getmaxyx,       1, 1
    WIN_M getparyx,       cwm_getparyx,       1, 1
    WIN_M getstr,         cwm_getstr,         1, 4
    WIN_M getyx,          cwm_getyx,          1, 1
    WIN_M hline,          cwm_hline,          3, 6
    WIN_M idcok,          cwm_idcok,          2, 2
    WIN_M idlok,          cwm_idlok,          2, 2
    WIN_M immedok,        cwm_immedok,        2, 2
    WIN_M inch,           cwm_inch,           1, 3
    WIN_M insch,          cwm_insch,          2, 5
    WIN_M insdelln,       cwm_insdelln,       2, 2
    WIN_M insertln,       cwm_insertln,       1, 1
    WIN_M insnstr,        cwm_insnstr,        3, 6
    WIN_M insstr,         cwm_insstr,         2, 5
    WIN_M instr,          cwm_instr,          1, 4
    WIN_M is_linetouched, cwm_is_linetouched, 2, 2
    WIN_M is_wintouched,  cwm_is_wintouched,  1, 1
    WIN_M keypad,         cwm_keypad,         2, 2
    WIN_M leaveok,        cwm_leaveok,        2, 2
    WIN_M move,           cwm_move,           3, 3
    WIN_M mvderwin,       cwm_mvderwin,       3, 3
    WIN_M mvwin,          cwm_mvwin,          3, 3
    WIN_M nodelay,        cwm_nodelay,        2, 2
    WIN_M notimeout,      cwm_notimeout,      2, 2
    WIN_M noutrefresh,    cwm_noutrefresh,    1, 7
    WIN_M overlay,        cwm_overlay,        2, 8
    WIN_M overwrite,      cwm_overwrite,      2, 8
    WIN_M putwin,         cwm_putwin,         2, 2
    WIN_M redrawln,       cwm_redrawln,       3, 3
    WIN_M redrawwin,      cwm_redrawwin,      1, 1
    WIN_M refresh,        cwm_refresh,        1, 7
    WIN_M resize,         cwm_resize,         3, 3
    WIN_M scroll,         cwm_scroll,         1, 2
    WIN_M scrollok,       cwm_scrollok,       2, 2
    WIN_M setscrreg,      cwm_setscrreg,      3, 3
    WIN_M standend,       cwm_standend,       1, 1
    WIN_M standout,       cwm_standout,       1, 1
    WIN_M subpad,         cwm_subpad,         3, 5
    WIN_M subwin,         cwm_subwin,         3, 5
    WIN_M syncdown,       cwm_syncdown,       1, 1
    WIN_M syncok,         cwm_syncok,         2, 2
    WIN_M syncup,         cwm_syncup,         1, 1
    WIN_M timeout,        cwm_timeout,        2, 2
    WIN_M touchline,      cwm_touchline,      3, 4
    WIN_M touchwin,       cwm_touchwin,       1, 1
    WIN_M untouchwin,     cwm_untouchwin,     1, 1
    WIN_M vline,          cwm_vline,          3, 6
    dq 0, 0, 0, 0

section .data
align 8
global curses_win_type
curses_win_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0, ob_mutex=0
    dq type_type                        ; ob_type
    dq cw_tname                         ; tp_name
    dq CURSES_WIN_SZ                    ; tp_basicsize
    dq cw_dealloc                       ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq cw_getattr                       ; tp_getattr
    dq cw_setattr                       ; tp_setattr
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
    dq TYPE_FLAG_FINAL                  ; tp_flags
    dq 0                                ; tp_bases
    dq 0                                ; tp_traverse
    dq 0                                ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
