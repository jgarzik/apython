; ctypes.asm - the `_ctypescore` module: dlopen, raw memory and libffi.
;
; The same split src/modules/zlib.asm's header states as a contract.  What is
; genuinely C lives here -- the dynamic loader, reading and writing memory at
; an address, and the call through libffi -- and everything a Python program
; sees is lib/_ctypes.py: the metatypes, _SimpleCData, Structure, Union,
; Array, _Pointer and CFuncPtr, the layout rules, the conversions.  So every
; function here takes a fixed number of positional arguments and answers with
; an int, a bytes, a str or None.
;
; Unlike the other shims, an argument here IS a raw address.  That is the
; whole of ctypes: a program that can call `memmove` can already write
; anywhere, and CPython's _ctypes dereferences whatever integer it is handed
; in exactly the same way.  So nothing here is a handle table.
;
; The ffi_cif, the ffi_type structs and the argument-pointer array are built
; by lib/_ctypes.py in memory it owns (a bytearray's buffer, whose address
; `addr` answers), so the assembly never needs to know a ctypes type.  The
; call itself is libffi's.
;
; A callback is one trampoline, cx_tramp, for every CFUNCTYPE.  libffi hands
; it the return slot and the argument-pointer array, and it hands both on to
; the Python callable the closure was made for, as two ints; the Python side
; knows the signature and does the conversions.  Calling Python from here is
; what src/modules/pyexpat_cb.asm's header explains: a called Python function
; that raises returns normally with current_exception set, so the C frames
; between here and ffi_call are left intact.  The Python side catches
; everything itself and reports it as unraisable, as CPython does; the clear
; below is only a backstop.
;
;   **NEVER JUMP INTO THE UNWINDER FROM cx_tramp.**  It would discard the C
;   frames of whatever library is calling back.  Nothing else in this file
;   jumps either: a refused argument is recorded and returned as 0.

%include "macros.inc"
%include "object.inc"
%include "attach.inc"


extern dict_new
extern module_new
extern str_from_cstr_heap
extern obj_decref
extern builtin_func_new
extern bytes_from_data
extern bytes_type
extern bytearray_type
extern memoryview_type
extern str_type
extern tuple_type
extern ap_malloc
extern ap_free
extern ap_memcpy
extern memoryview_alloc_shared
extern memoryview_compute_contig
extern PyBuffer_FillContiguousStrides
extern exc_ValueError_type
extern obj_as_index
extern obj_call_n
extern set_exception
extern set_type_error_with_name
extern exc_TypeError_type

extern dlopen
extern dlsym
extern dlclose
extern dlerror
extern strlen
extern __errno_location
extern ffi_prep_cif
extern ffi_prep_cif_var
extern ffi_call
extern ffi_closure_alloc
extern ffi_closure_free
extern ffi_prep_closure_loc

CX_CLOSURE_SIZE equ 64          ; sizeof(ffi_closure) is 56 on x86-64

section .text

;; ============================================================================
;; cx_arg_i64(rdi = args, rsi = index) -> rax = the int
;; Fails: -1
;;
;; -1 is also an answer -- an address is any 64 bits -- so the caller asks
;; whether an exception came with it.
;; ============================================================================
DEF_FUNC_BARE_LOCAL cx_arg_i64
    mov rdi, [rdi + rsi*8]
    sub rsp, 8                  ; a call, so the refusal can be seen
    call obj_as_index           ; err: its -1 and its exception are this one's
    add rsp, 8
    ret
END_FUNC cx_arg_i64

;; ============================================================================
;; cx_buffer(rdi = a Value) -> rax = data pointer, rdx = length, ecx = 1;
;;   ecx = 0 when it is not a bytes, a bytearray or a contiguous memoryview
;;
;; lib/_ctypes.py wraps anything else that has a buffer in a memoryview first,
;; so these three are all this needs to know.  An empty bytearray may have no
;; buffer at all; it answers 0 too, which the caller reads as "no address".
;; ============================================================================
DEF_FUNC_BARE_LOCAL cx_buffer
    V_TEST_PTR rdi, rax
    ja .cb_no
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .cb_bytes
    lea rcx, [rel bytearray_type]
    cmp rax, rcx
    je .cb_bytearray
    lea rcx, [rel memoryview_type]
    cmp rax, rcx
    jne .cb_no
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .cb_no
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jz .cb_no
    mov rax, [rdi + PyMemoryViewObject.mv_buf]
    mov rdx, [rdi + PyMemoryViewObject.mv_len]
    mov ecx, 1
    ret
.cb_bytearray:
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    mov ecx, 1
    ret
.cb_bytes:
    mov rdx, [rdi + PyBytesObject.ob_size]
    lea rax, [rdi + PyBytesObject.data]
    mov ecx, 1
    ret
.cb_no:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    ret
END_FUNC cx_buffer

;; ============================================================================
;; cx_ret_int(rdi = int64) -> rax = the int as a Value
;;
;; Called as a function's last act; the caller's own `leave; ret` follows.
;; ============================================================================
DEF_FUNC_LOCAL cx_ret_int
    call val_from_i64
    leave
    ret
END_FUNC cx_ret_int

;; ============================================================================
;; cx_ret_none() -> rax = None, a new reference
;; ============================================================================
DEF_FUNC_BARE_LOCAL cx_ret_none
    LOAD_NONE rax
    INCREF rax
    ret
END_FUNC cx_ret_none

;; ============================================================================
;; cx_nargs() -> rax = 0 to the CALLER of whoever jumped here, with the one
;;   arity TypeError every function shares pending
;;
;; JUMPED to, never called, and only from a function whose frame is DEF_FUNC's
;; own with nothing pushed on it: the `leave` below is that function's, and
;; the 0 goes back to its caller.  One exit can serve them all because none
;; of them holds anything when it refuses -- every argument is converted
;; before the first allocation, and the arguments are the interpreter's.
;; ============================================================================
DEF_FUNC_BARE_LOCAL cx_nargs
    and rsp, -16                ; the jumper's frame, whatever its depth: `leave`
                                ; below restores rsp from rbp
    SET_EXC exc_TypeError_type, "_ctypescore: wrong number of arguments"
    xor eax, eax
    leave
    ret
END_FUNC cx_nargs

;; ============================================================================
;; cx_fail() -> rax = 0 to the caller of whoever jumped here
;;
;; The same shared exit, for an exception that is already pending.
;; ============================================================================
DEF_FUNC_BARE_LOCAL cx_fail
    xor eax, eax
    leave
    ret
END_FUNC cx_fail

;; ============================================================================
;; _ctypescore.dlopen(name, mode) -> int handle, 0 on failure
;;
;; name is a bytes (lib/_ctypes.py fsencodes) or None, which is dlopen(NULL):
;; the program itself and everything it was linked against.
;; ============================================================================
DO_ARGS  equ 8
DO_MODE  equ 16
DO_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cx_dlopen, DO_FRAME
    cmp rsi, 2
    jne cx_nargs
    mov [rbp - DO_ARGS], rdi
    mov esi, 1
    call cx_arg_i64
    ERR_M1 cx_fail
    mov [rbp - DO_MODE], rax
    mov rax, [rbp - DO_ARGS]
    mov rdi, [rax]
    LOAD_NONE rcx
    cmp rdi, rcx
    je .do_null
    call cx_buffer
    test ecx, ecx
    jz .do_type
    mov rdi, rax
    jmp .do_go
.do_null:
    xor edi, edi
.do_go:
    mov esi, [rbp - DO_MODE]
    call dlopen wrt ..plt
    mov rdi, rax
    call cx_ret_int
    leave
    ret
.do_type:
    FAIL exc_TypeError_type, "_ctypescore.dlopen: name must be bytes or None", cx_fail
END_FUNC cx_dlopen

;; ============================================================================
;; _ctypescore.dlsym(handle, name) -> int address, 0 when not found
;; ============================================================================
DS_ARGS  equ 8
DS_H     equ 16
DS_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cx_dlsym, DS_FRAME
    cmp rsi, 2
    jne cx_nargs
    mov [rbp - DS_ARGS], rdi
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    mov [rbp - DS_H], rax
    mov rax, [rbp - DS_ARGS]
    mov rdi, [rax + 8]
    call cx_buffer
    test ecx, ecx
    jz .ds_type
    mov rsi, rax
    mov rdi, [rbp - DS_H]
    call dlsym wrt ..plt
    mov rdi, rax
    call cx_ret_int
    leave
    ret
.ds_type:
    FAIL exc_TypeError_type, "_ctypescore.dlsym: name must be bytes", cx_fail
END_FUNC cx_dlsym

;; ============================================================================
;; _ctypescore.dlclose(handle) -> int, dlclose's own answer
;; ============================================================================
DEF_FUNC_LOCAL cx_dlclose
    cmp rsi, 1
    jne cx_nargs
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    mov rdi, rax
    call dlclose wrt ..plt
    movsxd rdi, eax
    call cx_ret_int
    leave
    ret
END_FUNC cx_dlclose

;; ============================================================================
;; _ctypescore.dlerror() -> str, or None when nothing has failed since the
;;   last call
;; ============================================================================
DEF_FUNC_LOCAL cx_dlerror
    call dlerror wrt ..plt
    test rax, rax
    jz .de_none
    mov rdi, rax
    call str_from_cstr_heap
    leave
    ret
.de_none:
    call cx_ret_none
    leave
    ret
END_FUNC cx_dlerror

;; ============================================================================
;; _ctypescore.addr(obj) -> int, the address of a bytes, bytearray or
;;   memoryview's data
;;
;; What every ctypes instance's own memory hangs off: lib/_ctypes.py owns its
;; buffers as bytearrays, which never move while they are not resized.
;; ============================================================================
AD_OBJ   equ 8
AD_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cx_addr, AD_FRAME
    cmp rsi, 1
    jne cx_nargs
    mov rdi, [rdi]
    mov [rbp - AD_OBJ], rdi
    call cx_buffer
    test ecx, ecx
    jz .ad_type
    mov rdi, rax
    call cx_ret_int
    leave
    ret
.ad_type:
    lea rdi, [rel cx_e_buffer]
    mov rsi, [rbp - AD_OBJ]
    call set_type_error_with_name
    xor eax, eax
    leave
    ret
END_FUNC cx_addr

;; ============================================================================
;; _ctypescore.read(address, n) -> bytes, the n bytes there
;; ============================================================================
RD_ARGS  equ 8
RD_ADDR  equ 16
RD_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cx_read, RD_FRAME
    cmp rsi, 2
    jne cx_nargs
    mov [rbp - RD_ARGS], rdi
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    mov [rbp - RD_ADDR], rax
    mov rdi, [rbp - RD_ARGS]
    mov esi, 1
    call cx_arg_i64
    ERR_M1 cx_fail
    mov rsi, rax
    test rsi, rsi
    jg .rd_some
    xor esi, esi
.rd_some:
    mov rdi, [rbp - RD_ADDR]
    call bytes_from_data
    leave
    ret
END_FUNC cx_read

;; ============================================================================
;; _ctypescore.write(address, data) -> None; copies all of data there
;; ============================================================================
WR_ARGS  equ 8
WR_ADDR  equ 16
WR_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cx_write, WR_FRAME
    cmp rsi, 2
    jne cx_nargs
    mov [rbp - WR_ARGS], rdi
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    mov [rbp - WR_ADDR], rax
    mov rax, [rbp - WR_ARGS]
    mov rdi, [rax + 8]
    call cx_buffer
    test ecx, ecx
    jz .wr_type
    test rdx, rdx
    jz .wr_done
    mov rsi, rax
    mov rdi, [rbp - WR_ADDR]
    call ap_memcpy
.wr_done:
    call cx_ret_none
    leave
    ret
.wr_type:
    FAIL exc_TypeError_type, "_ctypescore.write: data must be bytes-like", cx_fail
END_FUNC cx_write

;; ============================================================================
;; _ctypescore.strlen(address) -> int
;; ============================================================================
DEF_FUNC_LOCAL cx_strlen
    cmp rsi, 1
    jne cx_nargs
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    mov rdi, rax
    call strlen wrt ..plt
    mov rdi, rax
    call cx_ret_int
    leave
    ret
END_FUNC cx_strlen

;; ============================================================================
;; _ctypescore.wcslen(address) -> int, counting 4-byte wchar_t units
;; ============================================================================
DEF_FUNC_LOCAL cx_wcslen
    cmp rsi, 1
    jne cx_nargs
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    xor edi, edi
.wl_loop:
    cmp dword [rax + rdi*4], 0
    je .wl_done
    inc rdi
    jmp .wl_loop
.wl_done:
    call cx_ret_int
    leave
    ret
END_FUNC cx_wcslen

; The frame the functions below that take only ints share: their arguments,
; converted, at PC_V.
PC_ARGS  equ 8
PC_V     equ 56                 ; six int64s at [rbp-56 .. rbp-16]
PC_FRAME equ 64                 ; + 0 pushes = 64, 16-aligned

%macro CX_LOAD_INTS 1           ; %1 = how many arguments, into PC_V
    mov [rbp - PC_ARGS], rdi
%assign %%i 0
%rep %1
    mov rdi, [rbp - PC_ARGS]
    mov esi, %%i
    call cx_arg_i64
    ERR_M1 cx_fail
    mov [rbp - PC_V + %%i*8], rax
%assign %%i %%i+1
%endrep
%endmacro

;; ============================================================================
;; _ctypescore.prep_cif(cif, abi, nargs, rtype, atypes) -> int ffi_status
;;
;; Every argument is an address or a small int; the structs are lib/_ctypes.py's.
;; ============================================================================
DEF_FUNC_LOCAL cx_prep_cif, PC_FRAME
    cmp rsi, 5
    jne cx_nargs
    CX_LOAD_INTS 5
    mov rdi, [rbp - PC_V]
    mov esi, [rbp - PC_V + 8]
    mov edx, [rbp - PC_V + 16]
    mov rcx, [rbp - PC_V + 24]
    mov r8, [rbp - PC_V + 32]
    call ffi_prep_cif wrt ..plt
    mov edi, eax
    call cx_ret_int
    leave
    ret
END_FUNC cx_prep_cif

;; ============================================================================
;; _ctypescore.prep_cif_var(cif, abi, nfixed, ntotal, rtype, atypes) -> int
;;
;; The variadic form, for a function whose argtypes cover only its fixed part.
;; ============================================================================
DEF_FUNC_LOCAL cx_prep_cif_var, PC_FRAME
    cmp rsi, 6
    jne cx_nargs
    CX_LOAD_INTS 6
    mov rdi, [rbp - PC_V]
    mov esi, [rbp - PC_V + 8]
    mov edx, [rbp - PC_V + 16]
    mov ecx, [rbp - PC_V + 24]
    mov r8, [rbp - PC_V + 32]
    mov r9, [rbp - PC_V + 40]
    call ffi_prep_cif_var wrt ..plt
    mov edi, eax
    call cx_ret_int
    leave
    ret
END_FUNC cx_prep_cif_var

;; ============================================================================
;; cx_swap_errno() -> exchanges the real errno with ours
;;
;; CPython swaps on the way in AND on the way out, so the caller's errno is
;; what it was before the call and ours is what the function left.
;; ============================================================================
DEF_FUNC_LOCAL cx_swap_errno
    call __errno_location wrt ..plt
    mov ecx, [rax]
    mov edx, [gs:ThreadState.cx_errno]
    mov [rax], edx
    mov [gs:ThreadState.cx_errno], ecx
    leave
    ret
END_FUNC cx_swap_errno

;; ============================================================================
;; _ctypescore.call(cif, fn, rvalue, avalues, use_errno) -> None
;;
;; ffi_call itself.  A callback the function makes runs Python inside it;
;; see the header for why that needs nothing more here.
;; ============================================================================
DEF_FUNC_LOCAL cx_call, PC_FRAME
    cmp rsi, 5
    jne cx_nargs
    CX_LOAD_INTS 5
    cmp qword [rbp - PC_V + 32], 0
    je .cc_call
    call cx_swap_errno
.cc_call:
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - PC_V]
    mov rsi, [rbp - PC_V + 8]
    mov rdx, [rbp - PC_V + 16]
    mov rcx, [rbp - PC_V + 24]
    call ffi_call wrt ..plt
    ALLOW_THREADS_END
    cmp qword [rbp - PC_V + 32], 0
    je .cc_done
    call cx_swap_errno
.cc_done:
    call cx_ret_none
    leave
    ret
END_FUNC cx_call

;; ============================================================================
;; _ctypescore.closure(cif, callable, out) -> int, the writable closure, or 0
;;
;; Writes the EXECUTABLE address -- the function pointer C will call -- into
;; the 8 bytes at `out`.  The callable is borrowed: lib/_ctypes.py keeps it,
;; and the cif, alive for as long as the closure.
;; ============================================================================
DEF_FUNC_LOCAL cx_closure, PC_FRAME
    cmp rsi, 3
    jne cx_nargs
    mov [rbp - PC_ARGS], rdi
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    mov [rbp - PC_V], rax
    mov rdi, [rbp - PC_ARGS]
    mov esi, 2
    call cx_arg_i64
    ERR_M1 cx_fail
    mov [rbp - PC_V + 8], rax
    mov rax, [rbp - PC_ARGS]
    mov rax, [rax + 8]
    mov [rbp - PC_V + 16], rax  ; the callable, a pointer Value

    mov edi, CX_CLOSURE_SIZE
    lea rsi, [rbp - PC_V + 24]
    call ffi_closure_alloc wrt ..plt
    test rax, rax
    jz .cl_fail
    mov [rbp - PC_V + 32], rax
    ; Enable and pin concurrent runtime mode before handing a Python callback
    ; pointer to native C code (which may invoke it from a foreign pthread).
    extern rt_pin_threading
    call rt_pin_threading
    mov rdi, [rbp - PC_V + 32]
    mov rsi, [rbp - PC_V]
    lea rdx, [rel cx_tramp]
    mov rcx, [rbp - PC_V + 16]
    mov r8, [rbp - PC_V + 24]
    call ffi_prep_closure_loc wrt ..plt
    test eax, eax
    jnz .cl_free
    mov rax, [rbp - PC_V + 8]
    mov rcx, [rbp - PC_V + 24]
    mov [rax], rcx
    mov rdi, [rbp - PC_V + 32]
    call cx_ret_int
    leave
    ret
.cl_free:
    mov rdi, [rbp - PC_V + 32]
    call ffi_closure_free wrt ..plt
.cl_fail:
    xor edi, edi
    call cx_ret_int
    leave
    ret
END_FUNC cx_closure

;; ============================================================================
;; _ctypescore.closure_free(closure) -> None
;; ============================================================================
DEF_FUNC_LOCAL cx_closure_free
    cmp rsi, 1
    jne cx_nargs
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    test rax, rax
    jz .cf_done
    mov rdi, rax
    call ffi_closure_free wrt ..plt
.cf_done:
    call cx_ret_none
    leave
    ret
END_FUNC cx_closure_free

;; ============================================================================
;; cx_tramp(rdi = ffi_cif*, rsi = return slot, rdx = void **args,
;;          rcx = user_data, the Python callable) -> nothing
;;
;; Called BY LIBFFI, from inside whatever C function is calling back.  Hands
;; the callable (ret, args) as two ints and drops whatever it answers.
;; ============================================================================
CT_UD    equ 8
CT_ARGS  equ 16
CT_V1    equ 24                 ; the Value pair, V0 below V1
CT_V0    equ 32
CT_RET   equ 40
CT_FLAG  equ 48                 ; rt_foreign_enter flag (0/1/2)
CT_FRAME equ 48                 ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL cx_tramp, CT_FRAME
    mov [rbp - CT_UD], rcx
    mov [rbp - CT_ARGS], rdx
    mov [rbp - CT_RET], rsi
    extern rt_foreign_enter
    call rt_foreign_enter
    mov [rbp - CT_FLAG], eax
    mov rdi, [rbp - CT_RET]
    call val_from_i64
    mov [rbp - CT_V0], rax
    mov rdi, [rbp - CT_ARGS]
    call val_from_i64
    mov [rbp - CT_V1], rax

    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, [rbp - CT_UD]
    lea rsi, [rbp - CT_V0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .ct_raised
    DECREF_V rax, rcx
    jmp .ct_out
.ct_raised:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ct_out
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ct_out:
    mov rax, [rbp - CT_V0]
    DECREF_V rax, rcx
    mov rax, [rbp - CT_V1]
    DECREF_V rax, rcx
    mov edi, [rbp - CT_FLAG]
    extern rt_foreign_leave
    call rt_foreign_leave
    leave
    ret
END_FUNC cx_tramp

;; ============================================================================
;; _ctypescore.errno_get() -> int, the ctypes-private errno
;; ============================================================================
DEF_FUNC_LOCAL cx_errno_get
    movsxd rdi, dword [gs:ThreadState.cx_errno]
    call cx_ret_int
    leave
    ret
END_FUNC cx_errno_get

;; ============================================================================
;; _ctypescore.errno_set(value) -> int, the old one
;; ============================================================================
ES_OLD   equ 8
ES_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cx_errno_set, ES_FRAME
    cmp rsi, 1
    jne cx_nargs
    movsxd rax, dword [gs:ThreadState.cx_errno]
    mov [rbp - ES_OLD], rax
    xor esi, esi
    call cx_arg_i64
    ERR_M1 cx_fail
    mov [gs:ThreadState.cx_errno], eax
    mov rdi, [rbp - ES_OLD]
    call cx_ret_int
    leave
    ret
END_FUNC cx_errno_set

;; ============================================================================
;; _ctypescore.errno_swap() -> None
;;
;; What a callback made with use_errno=True does around the Python call, the
;; mirror image of cx_call's two swaps.
;; ============================================================================
DEF_FUNC_LOCAL cx_errno_swap
    call cx_swap_errno
    call cx_ret_none
    leave
    ret
END_FUNC cx_errno_swap

;; ============================================================================
;; cx_make_view(rdi = args, rsi = nargs) -> rax = PyMemoryViewObject* or 0
;; Fails: 0
;; _ctypescore.make_view(mv, fmt, itemsize, shape): clone a 1-D byte memoryview
;; with PEP 3118 format string, itemsize, and C-contiguous shape tuple.
;; ============================================================================
MV_ARGS  equ 8
MV_FMT   equ 16
MV_ISIZE equ 24
MV_NDIM  equ 32
MV_DIMS  equ 544            ; 64 qwords [rbp - MV_DIMS .. rbp - 32)
MV_FRAME equ 560            ; + 2 pushes (rbx, r12) = 576, 16-aligned
DEF_FUNC_LOCAL cx_make_view, MV_FRAME
    push rbx
    push r12
    cmp rsi, 4
    jne .mv_nargs
    mov [rbp - MV_ARGS], rdi

    ; args[0] must be memoryview
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .mv_type
    lea rcx, [rel memoryview_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .mv_type

    ; args[1] must be str
    mov rax, [rdi + ARG1]
    V_TEST_PTR rax, rcx
    ja .mv_type
    lea rcx, [rel str_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .mv_type
    mov [rbp - MV_FMT], rax

    ; args[2] = itemsize (>= 0)
    mov rdi, [rdi + ARG2]
    call obj_as_index
    ERR_M1 .mv_fail
    test rax, rax
    js .mv_bad_val
    mov [rbp - MV_ISIZE], rax

    ; args[3] must be tuple of non-negative ints (ndim <= 64)
    mov rdi, [rbp - MV_ARGS]
    mov rbx, [rdi + ARG3]
    V_TEST_PTR rbx, rcx
    ja .mv_type
    lea rcx, [rel tuple_type]
    cmp [rbx + PyObject.ob_type], rcx
    jne .mv_type
    mov r12, [rbx + PyTupleObject.ob_size]
    cmp r12, 64
    ja .mv_bad_val
    mov [rbp - MV_NDIM], r12
    mov rbx, [rbx + PyTupleObject.ob_item]
    xor r12d, r12d
.mv_dim_loop:
    cmp r12, [rbp - MV_NDIM]
    jge .mv_dims_done
    mov rdi, [rbx + r12*8]
    call obj_as_index
    ERR_M1 .mv_fail
    test rax, rax
    js .mv_bad_val
    mov [rbp - MV_DIMS + r12*8], rax
    inc r12
    jmp .mv_dim_loop

.mv_dims_done:
    ; Verify source view is C-contiguous and product(shape) * itemsize <= mv_len
    ; (ctypes.resize can enlarge mv_len past the type's original size; re-checked
    ; after obj_as_index calls in case __index__ released args[0]).
    mov rdi, [rbp - MV_ARGS]
    mov rdi, [rdi]
    MV_LIVE_OR rdi, .mv_bad_val
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jz .mv_bad_val
    mov eax, 1
    xor ecx, ecx
.mv_prod_loop:
    cmp rcx, [rbp - MV_NDIM]
    jge .mv_prod_done
    imul rax, [rbp - MV_DIMS + rcx*8]
    jo .mv_bad_val
    inc rcx
    jmp .mv_prod_loop
.mv_prod_done:
    imul rax, [rbp - MV_ISIZE]
    jo .mv_bad_val
    cmp rax, [rdi + PyMemoryViewObject.mv_len]
    jg .mv_bad_val

    call memoryview_alloc_shared
    ERR_NULL .mv_fail
    mov rbx, rax

    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_ARRAYS
    jz .mv_chk_fmt
    and qword [rbx + PyMemoryViewObject.mv_flags], ~MV_FLAG_OWNS_ARRAYS
    mov rdi, [rbx + PyMemoryViewObject.mv_shape]
    mov qword [rbx + PyMemoryViewObject.mv_shape], 0
    mov qword [rbx + PyMemoryViewObject.mv_strides], 0
    call ap_free
.mv_chk_fmt:
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_FORMAT
    jz .mv_copy_fmt
    and qword [rbx + PyMemoryViewObject.mv_flags], ~MV_FLAG_OWNS_FORMAT
    mov rdi, [rbx + PyMemoryViewObject.mv_format]
    mov qword [rbx + PyMemoryViewObject.mv_format], 0
    call ap_free
.mv_copy_fmt:
    mov r12, [rbp - MV_FMT]
    mov rdi, [r12 + PyStrObject.ob_size]
    inc rdi
    call ap_malloc
    mov [rbx + PyMemoryViewObject.mv_format], rax
    or qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_FORMAT
    mov rdi, rax
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, [r12 + PyStrObject.ob_size]
    inc rdx                         ; include NUL terminator
    call ap_memcpy

    mov rax, [rbp - MV_ISIZE]
    mov [rbx + PyMemoryViewObject.mv_itemsize], rax
    mov r12, [rbp - MV_NDIM]
    mov [rbx + PyMemoryViewObject.mv_ndim], r12
    mov qword [rbx + PyMemoryViewObject.mv_stride], 1

    test r12, r12
    jz .mv_0d
    cmp r12, 1
    je .mv_1d

    ; ndim > 1: allocate 2 * ndim * 8 bytes for shape + strides
    mov rdi, r12
    shl rdi, 4
    call ap_malloc
    mov [rbx + PyMemoryViewObject.mv_shape], rax
    lea rdx, [rax + r12*8]
    mov [rbx + PyMemoryViewObject.mv_strides], rdx
    or qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_ARRAYS
    mov rdi, rax
    lea rsi, [rbp - MV_DIMS]
    mov rdx, r12
    shl rdx, 3
    call ap_memcpy
    mov edi, r12d
    mov rsi, [rbx + PyMemoryViewObject.mv_shape]
    mov rdx, [rbx + PyMemoryViewObject.mv_strides]
    mov rcx, [rbx + PyMemoryViewObject.mv_itemsize]
    mov r8b, 'C'
    call PyBuffer_FillContiguousStrides
    mov rdi, rbx
    call memoryview_compute_contig
    mov rax, rbx
    jmp .mv_done

.mv_0d:
    mov qword [rbx + PyMemoryViewObject.mv_shape], 0
    mov qword [rbx + PyMemoryViewObject.mv_strides], 0
    or qword [rbx + PyMemoryViewObject.mv_flags], \
        MV_FLAG_C_CONTIG | MV_FLAG_F_CONTIG | MV_FLAG_ANY_CONTIG
    mov rax, rbx
    jmp .mv_done

.mv_1d:
    mov rax, [rbp - MV_DIMS]
    mov [rbx + PyMemoryViewObject.mv_small_shape], rax
    lea rcx, [rbx + PyMemoryViewObject.mv_small_shape]
    mov [rbx + PyMemoryViewObject.mv_shape], rcx
    mov rax, [rbx + PyMemoryViewObject.mv_itemsize]
    mov [rbx + PyMemoryViewObject.mv_small_stride], rax
    lea rcx, [rbx + PyMemoryViewObject.mv_small_stride]
    mov [rbx + PyMemoryViewObject.mv_strides], rcx
    or qword [rbx + PyMemoryViewObject.mv_flags], \
        MV_FLAG_C_CONTIG | MV_FLAG_F_CONTIG | MV_FLAG_ANY_CONTIG
    mov rax, rbx
    jmp .mv_done

.mv_nargs:
    SET_EXC exc_TypeError_type, "wrong number of arguments"
    jmp .mv_fail
.mv_type:
    SET_EXC exc_TypeError_type, "invalid argument type"
    jmp .mv_fail
.mv_bad_val:
    SET_EXC exc_ValueError_type, "invalid memoryview shape or itemsize"
.mv_fail:
    RET_NULL
.mv_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC cx_make_view

;; ============================================================================
;; ctypes_module_create() -> rax = the module object
;; ============================================================================
CMC_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC ctypes_module_create, CMC_FRAME
    push rbx
    push r12
    call dict_new
    mov r12, rax                ; MODULE_ADD_FUNC reads the dict from r12

    MODULE_ADD_FUNC cx_dlopen,       cn_dlopen
    MODULE_ADD_FUNC cx_dlsym,        cn_dlsym
    MODULE_ADD_FUNC cx_dlclose,      cn_dlclose
    MODULE_ADD_FUNC cx_dlerror,      cn_dlerror
    MODULE_ADD_FUNC cx_addr,         cn_addr
    MODULE_ADD_FUNC cx_read,         cn_read
    MODULE_ADD_FUNC cx_write,        cn_write
    MODULE_ADD_FUNC cx_strlen,       cn_strlen
    MODULE_ADD_FUNC cx_wcslen,       cn_wcslen
    MODULE_ADD_FUNC cx_prep_cif,     cn_prep_cif
    MODULE_ADD_FUNC cx_prep_cif_var, cn_prep_cif_var
    MODULE_ADD_FUNC cx_call,         cn_call
    MODULE_ADD_FUNC cx_closure,      cn_closure
    MODULE_ADD_FUNC cx_closure_free, cn_closure_free
    MODULE_ADD_FUNC cx_errno_get,    cn_errno_get
    MODULE_ADD_FUNC cx_errno_set,    cn_errno_set
    MODULE_ADD_FUNC cx_errno_swap,   cn_errno_swap
    MODULE_ADD_FUNC cx_make_view,    cn_make_view

    lea rdi, [rel cn_name]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctypes_module_create

section .rodata
cn_name:         db "_ctypescore", 0
cn_dlopen:       db "dlopen", 0
cn_dlsym:        db "dlsym", 0
cn_dlclose:      db "dlclose", 0
cn_dlerror:      db "dlerror", 0
cn_addr:         db "addr", 0
cn_read:         db "read", 0
cn_write:        db "write", 0
cn_strlen:       db "strlen", 0
cn_wcslen:       db "wcslen", 0
cn_prep_cif:     db "prep_cif", 0
cn_prep_cif_var: db "prep_cif_var", 0
cn_call:         db "call", 0
cn_closure:      db "closure", 0
cn_closure_free: db "closure_free", 0
cn_errno_get:    db "errno_get", 0
cn_errno_set:    db "errno_set", 0
cn_errno_swap:   db "errno_swap", 0
cn_make_view:    db "make_view", 0
cx_e_buffer:     db `a bytes-like object is required, not '\x01'`, 0
