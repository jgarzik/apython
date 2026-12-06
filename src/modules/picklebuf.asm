; modules/picklebuf.asm - Native pickle.PickleBuffer type (_picklecore)
;
; Implements CPython's PyPickleBufferObject with native PyBufferProcs,
; raw(), release(), GC traverse/clear, weakref support, and PEP 688
; __buffer__ / __release_buffer__ wrappers.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern ap_free
extern dict_add_builtin_func
extern dict_new
extern dict_set_str
extern exc_BufferError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern memoryview_from_object
extern module_new
extern mv_format_B
extern none_singleton
extern obj_decref
extern PyBuffer_IsContiguous
extern PyBuffer_Release
extern PyObject_GetBuffer
extern set_exception
extern str_from_cstr_heap
extern type_stamp_methods
extern type_type
extern wrap_buffer_common
extern wrap_releasebuffer

section .text

;; ============================================================================
;; picklebuf_create(rdi = base Value) -> PyPickleBufferObject* or 0
;; Fails: 0
;; ============================================================================
PBC_BASE  equ 8
PBC_FRAME equ 8                 ; + 1 push (rbx) = 16, 16-aligned
DEF_FUNC_LOCAL picklebuf_create, PBC_FRAME
    push rbx
    mov [rbp - PBC_BASE], rdi
    mov edi, PyPickleBufferObject_size
    lea rsi, [rel picklebuf_type]
    call gc_alloc
    mov rbx, rax
    mov qword [rbx + PyPickleBufferObject.pb_view + Py_buffer.obj], 0

    mov rdi, [rbp - PBC_BASE]
    lea rsi, [rbx + PyPickleBufferObject.pb_view]
    mov edx, PyBUF_FULL_RO
    call PyObject_GetBuffer
    ERR_M1 .pbc_fail

    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
.pbc_fail:
    mov rdi, rbx
    call gc_dealloc
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC picklebuf_create

;; ============================================================================
;; picklebuf_tp_new(rdi = type, rsi = args, rdx = nargs) -> PickleBuffer or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL picklebuf_tp_new
    NO_KEYWORDS_RET "PickleBuffer() takes no keyword arguments", .pbt_fail
    cmp rdx, 1
    jne .pbt_arity
    mov rdi, [rsi]
    call picklebuf_create       ; err: result propagated directly
    leave
    ret
.pbt_arity:
    SET_EXC exc_TypeError_type, "PickleBuffer() takes exactly one argument"
.pbt_fail:
    xor eax, eax
    leave
    ret
END_FUNC picklebuf_tp_new

;; ============================================================================
;; picklebuf_bf_getbuffer(rdi = self, rsi = Py_buffer*, edx = flags)
;;   -> rax = 0 ok, -1 err
;; Fails: -1
;; ============================================================================
global picklebuf_bf_getbuffer
DEF_FUNC picklebuf_bf_getbuffer
    mov rcx, [rdi + PyPickleBufferObject.pb_view + Py_buffer.obj]
    test rcx, rcx
    jz .pbg_released
    mov rdi, rcx
    call PyObject_GetBuffer     ; err: return code propagated directly
    leave
    ret
.pbg_released:
    SET_EXC exc_ValueError_type, "operation forbidden on released PickleBuffer object"
    mov rax, -1
    leave
    ret
END_FUNC picklebuf_bf_getbuffer

;; ============================================================================
;; picklebuf_bf_releasebuffer(rdi = self, rsi = Py_buffer*) -> void
;; ============================================================================
DEF_FUNC_BARE picklebuf_bf_releasebuffer
    ret
END_FUNC picklebuf_bf_releasebuffer

;; ============================================================================
;; picklebuf_dunder_buffer(rdi = args, rsi = nargs) -> memoryview or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE picklebuf_dunder_buffer
    lea rdx, [rel picklebuf_bf_getbuffer]
    jmp wrap_buffer_common
END_FUNC picklebuf_dunder_buffer

;; ============================================================================
;; picklebuf_m_raw(rdi = args, rsi = nargs) -> memoryview or 0
;; Fails: 0
;; Returns a new 1-D unsigned-byte memoryview over the contiguous raw buffer.
;; ============================================================================
PBR_SELF  equ 8
PBR_FRAME equ 8                 ; + 1 push (rbx) = 16, 16-aligned
DEF_FUNC_LOCAL picklebuf_m_raw, PBR_FRAME
    push rbx
    NO_KEYWORDS_RET "raw() takes no keyword arguments", .pbr_fail
    cmp rsi, 1
    jne .pbr_arity
    mov rbx, [rdi]
    mov [rbp - PBR_SELF], rbx

    cmp qword [rbx + PyPickleBufferObject.pb_view + Py_buffer.obj], 0
    je .pbr_released
    cmp qword [rbx + PyPickleBufferObject.pb_view + Py_buffer.suboffsets], 0
    jne .pbr_noncontig
    lea rdi, [rbx + PyPickleBufferObject.pb_view]
    mov sil, 'A'
    call PyBuffer_IsContiguous
    test eax, eax
    jz .pbr_noncontig

    mov rdi, rbx
    call memoryview_from_object
    ERR_NULL .pbr_fail
    mov rbx, rax

    ; Mutate fresh memoryview into a raw 1-D unsigned-byte ('B') view
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_ARRAYS
    jz .pbr_set_raw
    and qword [rbx + PyMemoryViewObject.mv_flags], ~MV_FLAG_OWNS_ARRAYS
    mov rdi, [rbx + PyMemoryViewObject.mv_shape]
    call ap_free
.pbr_set_raw:
    lea rax, [rel mv_format_B]
    mov [rbx + PyMemoryViewObject.mv_format], rax
    mov qword [rbx + PyMemoryViewObject.mv_ndim], 1
    mov qword [rbx + PyMemoryViewObject.mv_itemsize], 1
    mov qword [rbx + PyMemoryViewObject.mv_stride], 1
    mov rax, [rbx + PyMemoryViewObject.mv_len]
    mov [rbx + PyMemoryViewObject.mv_small_shape], rax
    lea rax, [rbx + PyMemoryViewObject.mv_small_shape]
    mov [rbx + PyMemoryViewObject.mv_shape], rax
    mov qword [rbx + PyMemoryViewObject.mv_small_stride], 1
    lea rax, [rbx + PyMemoryViewObject.mv_small_stride]
    mov [rbx + PyMemoryViewObject.mv_strides], rax
    or qword [rbx + PyMemoryViewObject.mv_flags], \
        MV_FLAG_C_CONTIG | MV_FLAG_F_CONTIG | MV_FLAG_ANY_CONTIG
    mov rax, rbx
    pop rbx
    leave
    ret
.pbr_arity:
    SET_EXC exc_TypeError_type, "raw() takes no arguments"
    jmp .pbr_fail
.pbr_released:
    SET_EXC exc_ValueError_type, "operation forbidden on released PickleBuffer object"
    jmp .pbr_fail
.pbr_noncontig:
    SET_EXC exc_BufferError_type, "cannot extract raw buffer from non-contiguous buffer"
.pbr_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC picklebuf_m_raw

;; ============================================================================
;; picklebuf_m_release(rdi = args, rsi = nargs) -> None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL picklebuf_m_release
    NO_KEYWORDS_RET "release() takes no keyword arguments", .pbrel_fail
    cmp rsi, 1
    jne .pbrel_arity
    mov rdi, [rdi]
    lea rdi, [rdi + PyPickleBufferObject.pb_view]
    call PyBuffer_Release
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.pbrel_arity:
    SET_EXC exc_TypeError_type, "release() takes no arguments"
.pbrel_fail:
    xor eax, eax
    leave
    ret
END_FUNC picklebuf_m_release

;; ============================================================================
;; GC traverse / clear / dealloc
;; ============================================================================
;; picklebuf_traverse(rdi = self, r14 = visitproc) -> void
DEF_FUNC_LOCAL picklebuf_traverse, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyPickleBufferObject.pb_view + Py_buffer.obj]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC picklebuf_traverse

;; picklebuf_clear(rdi = self) -> void
DEF_FUNC_LOCAL picklebuf_clear
    lea rdi, [rdi + PyPickleBufferObject.pb_view]
    call PyBuffer_Release
    leave
    ret
END_FUNC picklebuf_clear

;; picklebuf_dealloc(rdi = self) -> void
DEF_FUNC_LOCAL picklebuf_dealloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    lea rdi, [rbx + PyPickleBufferObject.pb_view]
    call PyBuffer_Release
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC picklebuf_dealloc

;; ============================================================================
;; picklecore_module_create() -> PyModuleObject*
;; ============================================================================
PCM_DICT  equ 8
PCM_NAME  equ 16
PCM_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global picklecore_module_create
DEF_FUNC picklecore_module_create, PCM_FRAME
    push rbx
    ; Populate picklebuf_type.tp_dict once
    lea rax, [rel picklebuf_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .pcm_type_ready
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel pb_m_raw]
    lea rdx, [rel picklebuf_m_raw]
    call dict_add_builtin_func
    mov rdi, rbx
    lea rsi, [rel pb_m_release]
    lea rdx, [rel picklebuf_m_release]
    call dict_add_builtin_func
    mov rdi, rbx
    lea rsi, [rel pb_m_buffer]
    lea rdx, [rel picklebuf_dunder_buffer]
    call dict_add_builtin_func
    mov rdi, rbx
    lea rsi, [rel pb_m_relbuf]
    lea rdx, [rel wrap_releasebuffer]
    call dict_add_builtin_func
    lea rdi, [rel picklebuf_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods

.pcm_type_ready:
    call dict_new
    mov [rbp - PCM_DICT], rax
    lea rdi, [rel pb_attr_name]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - PCM_DICT]
    mov rsi, rbx
    lea rdx, [rel picklebuf_type]
    call dict_set_str
    mov rdi, rbx
    call obj_decref

    lea rdi, [rel pcm_mod_name]
    call str_from_cstr_heap
    mov [rbp - PCM_NAME], rax
    mov rdi, rax
    mov rsi, [rbp - PCM_DICT]
    call module_new
    mov rbx, rax
    mov rdi, [rbp - PCM_DICT]
    call obj_decref
    mov rdi, [rbp - PCM_NAME]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC picklecore_module_create

section .rodata
pcm_mod_name:  db "_picklecore", 0
pb_tp_name:    db "pickle.PickleBuffer", 0
pb_attr_name:  db "PickleBuffer", 0
pb_m_raw:      db "raw", 0
pb_m_release:  db "release", 0
pb_m_buffer:   db "__buffer__", 0
pb_m_relbuf:   db "__release_buffer__", 0

align 8
picklebuf_as_buffer:
    dq picklebuf_bf_getbuffer
    dq picklebuf_bf_releasebuffer

section .data
align 8
global picklebuf_type
picklebuf_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq pb_tp_name               ; tp_name
    dq PyPickleBufferObject_size ; tp_basicsize
    dq picklebuf_dealloc        ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq picklebuf_tp_new         ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_WEAKREF | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq picklebuf_traverse       ; tp_traverse
    dq picklebuf_clear          ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq picklebuf_as_buffer      ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
