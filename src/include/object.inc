; object.inc - Object layout definitions for apython

%ifndef OBJECT_INC
%define OBJECT_INC

; PyObject base structure
struc PyObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
endstruc

OBJ_HEADER_SIZE equ PyObject_size  ; 24

; PyVarObject (variable-size objects)
struc PyVarObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:   resq 1    ; +24: number of items
endstruc

; CPython's integer hash modulus (PyHASH_MODULUS = 2^61 - 1 on 64-bit).
; sign(v) * (|v| mod PYHASH_MODULUS); see int_hash in src/pyo/int_arith.asm.
PYHASH_MODULUS equ 0x1FFFFFFFFFFFFFFF

; Integer object: sign-magnitude, 64-bit limbs, least significant first.
;
; A heap integer is immutable once it is published, and holds no value the
; immediate range [-2^50, 2^50) covers.  .size is the limb count with the
; integer's sign; .d points at the limbs.  Up to INT_INLINE_MAX limbs live in
; the fixed 64-byte block the per-thread free list recycles; a longer integer
; is one exact ap_malloc block with the limbs running on past .limbs.  In
; both .d points into the object itself and .alloc is 0.
;
; The three fields at +24 are laid out as GMP's mpz_t { int alloc, int size,
; limb *d } with alloc = 0, which GMP reads as "storage not mine": every
; mpz/mpn function may READ an integer through [obj + PyIntObject.mpz], none
; may write one in place.  Code that still builds a result with GMP calls
; __gmpz_init on a fresh fixed block and writes that; the limbs are then GMP's
; (.alloc != 0, .d points outside the object).  int_shrink, which every such
; path ends in, copies a result of up to INT_INLINE_MAX limbs back into the
; object and returns GMP's buffer; a longer result keeps GMP's buffer, reads
; exactly as any other integer does, and int_dealloc hands the buffer back
; with __gmpz_clear.
struc PyIntObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .mpz:       resb 16   ; +24: a read-only mpz_t view (alloc:4, size:4, *d:8)
    .limbs:     resq 3    ; +40: the limbs, as many as the value needs
endstruc
INT_INLINE_MAX equ 3                         ; limbs that fit the fixed, recycled block
PyIntObject.alloc equ PyIntObject.mpz        ; 0 unless GMP owns the limbs
PyIntObject.size  equ PyIntObject.mpz + 4    ; signed limb count; its sign is the integer's
PyIntObject.d     equ PyIntObject.mpz + 8    ; the mpz_t's limb pointer
INT_MAX_LIMBS  equ 1 << 28                   ; past this a result is refused
; Where GMP takes over from the limb loops in src/pyo/int_limb.asm, in limbs.
; Each was measured: below it the call into libgmp costs more than it saves.
INT_STR_NATIVE_MAX equ 3                     ; decimal conversion: mpz_get_str above
INT_DIV1_GMP_MIN   equ 12                    ; quotient by one limb: mpn_divrem_1 from here
INT_MOD1_GMP_MIN   equ 6                     ; remainder by one limb: mpn_mod_1 from here
INT_HASH_GMP_MIN   equ 40                    ; hash: mpn_mod_1 beats the shift-and-add loop from here
INT_MUL_GMP_MIN    equ 3                     ; smaller factor: mpn_mul / mpn_sqr from here

; %1 = where an integer object's limbs are; %2 = the object (may be %1).
%macro INT_OBJ_LIMBS 2
    mov %1, [%2 + PyIntObject.d]
%endmacro

; Load a heap integer's value when it fits an int64.
; %1 = PyIntObject* in / the int64 out, %2 = scratch, %3 = label taken when the
; integer is wider (with %1 no longer the object).
%macro INT_OBJ_I64 3
    movsxd %2, dword [%1 + PyIntObject.size]
    INT_OBJ_LIMBS %1, %1
    test %2, %2
    jz %%zero
    mov %1, [%1]                ; the low limb is the whole magnitude, or not
    cmp %2, 1
    je %%positive
    cmp %2, -1
    jne %3
    neg %1
    jns %3                      ; a magnitude past 2^63
    jmp %%done
%%positive:
    test %1, %1
    js %3                       ; 2^63 or more
    jmp %%done
%%zero:
    xor %1, %1
%%done:
%endmacro

; Float object (heap instances of float subclasses; exact float is an immediate)
struc PyFloatObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .value:     resq 1    ; +24: double value
endstruc

; Complex object.
;
; Unlike exact float (a NaN-boxed immediate; PyFloatObject serves float
; subclasses), a complex is always a heap object.  A pointer is its own
; Value, so the box is untouched and --selftest-value has nothing to say about
; it.  It holds two raw doubles and no references, so it is invisible to the
; collector: no tp_traverse, no tp_clear, no TYPE_FLAG_HAVE_GC, and ap_malloc
; rather than gc_alloc (gc_alloc hands back raw + GC_HEAD_SIZE, which
; obj_dealloc's plain-free path would hand to ap_free unshifted).
struc PyComplexObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .cval_real: resq 1    ; +24: double
    .cval_imag: resq 1    ; +32: double
endstruc

; String object
; A str stores UTF-8 and carries both lengths: ob_size is what the bytes
; occupy, ob_length is how many code points that is.  Python counts in code
; points, C counts in bytes, and almost every string here is ASCII -- where
; the two are equal, which is the fast path every code-point-aware operation
; checks first.
struc PyStrObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:   resq 1    ; +24: length in bytes
    .ob_hash:   resq 1    ; +32: cached hash (-1 = not computed)
    .ob_length: resq 1    ; +40: length in code points
    .ob_cp_index: resq 1  ; +48: lazy uint64_t[] byte offsets every 64 code points (or 0)
    .data:                 ; +56: null-terminated UTF-8 bytes (variable)
endstruc

STR_CP_IDX_SHIFT   equ 6
STR_CP_IDX_STRIDE  equ 64
STR_CP_IDX_MIN_LEN equ 128

; Bytes object
struc PyBytesObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:   resq 1    ; +24: length in bytes
    .data:                 ; +32: raw bytes (variable)
endstruc

; ByteArray object.  Unlike bytes, the data is OUT OF LINE because a bytearray
; is mutable and resizes in place.  ob_bytes is its own allocation, doubling
; as it fills, so appending n bytes costs O(n) copies in total.  The compiler's
; Buf is the same shape.
;
; The buffer is always NUL-terminated one byte past ob_size, so the data
; pointer can be handed to anything that wants a C string; ob_cap counts the
; usable bytes and excludes that terminator.
; array.array: a mutable sequence of C scalars, one typecode for the lot.
; ob_data holds RAW SCALARS and not Values -- an array of 'i' is four-byte
; machine integers -- which is why the type has no tp_traverse and no
; tp_clear: there is nothing in there for the collector to follow, and giving
; it one would have it read integers as pointers.
struc PyArrayObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:    resq 1   ; +24: item COUNT, not bytes
    .ob_cap:     resq 1   ; +32: items that fit in ob_data
    .ob_data:    resq 1   ; +40: the buffer, or 0 when empty
    .ob_code:    resq 1   ; +48: the typecode letter
    .ob_isize:   resq 1   ; +56: bytes per item
    .ob_kind:    resq 1   ; +64: AK_SIGNED / AK_UNSIGNED / AK_FLOAT / AK_UNICODE
    .ob_exports: resq 1   ; +72: live views over ob_data, which block a resize
endstruc

struc PyByteArrayObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:   resq 1    ; +24: length in bytes
    .ob_cap:    resq 1    ; +32: usable bytes at ob_bytes, excluding the NUL
    .ob_bytes:  resq 1    ; +40: the buffer
    .ob_exports: resq 1   ; +48: live memoryviews over it, which block a resize
endstruc

; Buffer protocol method table (CPython PyBufferProcs).
; PyTypeObject.tp_as_buffer points here (or 0 when the type exports no buffer).
struc PyBufferProcs
    .bf_getbuffer:     resq 1   ; +0:  (rdi=obj, rsi=Py_buffer*, edx=flags) -> eax=0 ok, -1 err
    .bf_releasebuffer: resq 1   ; +8:  (rdi=obj, rsi=Py_buffer*) -> void (may be 0)
endstruc

; Buffer descriptor (CPython Py_buffer), 96 bytes (16-byte aligned).
; Includes inline 1D small_shape/small_stride storage so 1D exporters avoid
; heap allocations when filling shape/strides.
struc Py_buffer
    .buf:          resq 1       ; +0:  void* data pointer
    .obj:          resq 1       ; +8:  owned PyObject* exporter (0 if released/none)
    .len:          resq 1       ; +16: total byte length (i64)
    .itemsize:     resq 1       ; +24: byte size of one item (i64)
    .readonly:     resd 1       ; +32: 1 = read-only, 0 = writable
    .ndim:         resd 1       ; +36: number of dimensions (0..64)
    .format:       resq 1       ; +40: C string format (e.g. "B"), or 0
    .shape:        resq 1       ; +48: i64[ndim] pointer, or 0
    .strides:      resq 1       ; +56: i64[ndim] pointer (in BYTES), or 0
    .suboffsets:   resq 1       ; +64: i64[ndim] pointer, or 0
    .internal:     resq 1       ; +72: exporter-private pointer
    .small_shape:  resq 1       ; +80: inline 1D shape[0] storage
    .small_stride: resq 1       ; +88: inline 1D strides[0] storage
endstruc

; CPython PyBUF_* request flags (match inspect.BufferFlags)
PyBUF_SIMPLE         equ 0x0000
PyBUF_WRITABLE       equ 0x0001
PyBUF_FORMAT         equ 0x0004
PyBUF_ND             equ 0x0008
PyBUF_STRIDES        equ (0x0010 | PyBUF_ND)
PyBUF_C_CONTIGUOUS   equ (0x0020 | PyBUF_STRIDES)
PyBUF_F_CONTIGUOUS   equ (0x0040 | PyBUF_STRIDES)
PyBUF_ANY_CONTIGUOUS equ (0x0080 | PyBUF_STRIDES)
PyBUF_INDIRECT       equ (0x0100 | PyBUF_STRIDES)

PyBUF_CONTIG         equ (PyBUF_ND | PyBUF_WRITABLE)
PyBUF_CONTIG_RO      equ (PyBUF_ND)
PyBUF_STRIDED        equ (PyBUF_STRIDES | PyBUF_WRITABLE)
PyBUF_STRIDED_RO     equ (PyBUF_STRIDES)
PyBUF_RECORDS        equ (PyBUF_STRIDES | PyBUF_WRITABLE | PyBUF_FORMAT)
PyBUF_RECORDS_RO     equ (PyBUF_STRIDES | PyBUF_FORMAT)
PyBUF_FULL           equ (PyBUF_INDIRECT | PyBUF_WRITABLE | PyBUF_FORMAT)
PyBUF_FULL_RO        equ (PyBUF_INDIRECT | PyBUF_FORMAT)

PyBUF_MAX_NDIM       equ 64

; Managed buffer object (CPython _PyManagedBufferObject): owns one master
; Py_buffer shared across a memoryview and its slices/casts/toreadonly views.
struc PyManagedBufferObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .mb_exports:    resq 1      ; +24: count of live memoryviews sharing this mbuf
    .mb_flags:      resq 1      ; +32: MB_RELEASED
    .mb_master:     resb Py_buffer_size ; +40..+135: master Py_buffer
endstruc

MB_RELEASED equ 0x0001

; PEP 688 _buffer_wrapper object: owns the inner memoryview returned by
; __buffer__ and the exporter object so PyBuffer_Release invokes
; __release_buffer__ with the exact inner view.
struc PyBufferWrapperObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .bw_mv:         resq 1      ; +24: owned memoryview returned by __buffer__
    .bw_obj:        resq 1      ; +32: owned exporter object
endstruc

; BytesIO.getbuffer() exporter proxy (_io._BytesIOBuffer)
struc PyBytesIOBufObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .biob_bio:      resq 1      ; +24: owned PyBytesIOObject*
endstruc

; Native pickle.PickleBuffer (PEP 574 out-of-band buffer wrapper)
struc PyPickleBufferObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .pb_view:       resb Py_buffer_size ; +24..+119: exported Py_buffer
endstruc

; MemoryView object — reference to a slice/cast of a buffer-protocol exporter
struc PyMemoryViewObject
    .ob_ref_local:    resd 1
    .ob_ref_shared:   resd 1
    .ob_tid:          resd 1
    .ob_mutex:        resd 1
    .ob_type:         resq 1
    .mv_mbuf:         resq 1    ; +24: owned PyManagedBufferObject*, or 0 once released
    .mv_buf:          resq 1    ; +32: data start pointer (0 once released)
    .mv_len:          resq 1    ; +40: view length in BYTES
    .mv_itemsize:     resq 1    ; +48: bytes per item
    .mv_format:       resq 1    ; +56: struct format C string
    .mv_readonly:     resq 1    ; +64: 1 if read-only, 0 if writable
    .mv_stride:       resq 1    ; +72: 1D step in ITEMS (signed), valid when ndim==1
    .mv_exports:      resq 1    ; +80: active buffer exports from this memoryview
    .mv_hash:         resq 1    ; +88: cached hash (-1 if uncomputed; survives release)
    .mv_flags:        resq 1    ; +96: MV_FLAG_* bits
    .mv_ndim:         resq 1    ; +104: number of dimensions (0..64)
    .mv_shape:        resq 1    ; +112: i64[ndim] pointer (or 0 when ndim==0)
    .mv_strides:      resq 1    ; +120: i64[ndim] pointer in BYTES (or 0 when ndim==0)
    .mv_small_shape:  resq 1    ; +128: inline shape[0] for 1D views
    .mv_small_stride: resq 1    ; +136: inline strides[0] (bytes) for 1D views
endstruc

MV_RELEASED        equ 0
MV_FLAG_RELEASED   equ 0x0001
MV_FLAG_RESTRICTED equ 0x0002
MV_FLAG_C_CONTIG   equ 0x0004
MV_FLAG_F_CONTIG   equ 0x0008
MV_FLAG_ANY_CONTIG equ 0x0010
MV_FLAG_OWNS_ARRAYS equ 0x0020

; List object
struc PyListObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:   resq 1    ; +24: item count
    .allocated: resq 1    ; +32: capacity
    .ob_item:   resq 1    ; +40: ptr to payload (u64[]) array
endstruc

; Weak reference (src/pyo/weakrefmod.asm).  The referent is borrowed and is
; zeroed when it dies; the side table in that file owns the reference objects.
struc PyWeakRefObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .wr_object:   resq 1  ; +24: the referent, 0 once it is gone
    .wr_callback: resq 1  ; +32: owned callable, or 0
    .wr_hash:     resq 1  ; +40: cached hash, -1 until computed
endstruc

; Tuple object.
; For an exact tuple, .ob_item points at the inline payload immediately after
; this header; for structseq and tuple subclasses, .ob_item points at an
; out-of-line array so hidden structseq fields or __dict__/__slots__ can sit
; at PyTupleObject_size.
struc PyTupleObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:   resq 1    ; +24: item count
    .ob_hash:   resq 1    ; +32: cached hash (-1 = not computed)
    .ob_item:   resq 1     ; +40: ptr to payload (u64[]) array
endstruc

; Dict object
struc PyDictObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:   resq 1    ; +24: item count
    .capacity:  resq 1    ; +32: hash table capacity
    .dk_version: resq 1   ; +40: version counter (same cache line as ob_mutex)
    ; Cache line 1 (with 16-byte GC header, +48..+111 starts at 64-byte boundary
    ; in the 128-byte slab): read-mostly fields isolated from ob_mutex/dk_version.
    .entries:   resq 1    ; +48: ptr to entry array
    .dk_tombstones: resq 1 ; +56: count of deleted (holed) entries
    ; Compact dict layout fields (+64..+111).
    .dk_indices: resq 1   ; +64: ptr to int64[capacity], -1 empty, -2 dummy,
                          ;      else an index into .entries
    .dk_nentries: resq 1  ; +72: high-water mark of .entries in use
    ; Non-zero while every key in the table is an exact str -- vacuously true
    ; of an empty one, and cleared for good the moment a key of any other type
    ; goes in.  It is what lets the str probe loop skip asking whether the
    ; STORED key is a str too, which is a load and two compares on every
    ; hash-matching probe.  CPython's dk_kind, one bit of it.
    .dk_kind:  resd 1     ; +80: 1 while all keys are exact str
    .dk_flags: resd 1     ; +84: DICT_FLAG_* (shared IC reader quiescence)
    .dk_keys_version: resq 1 ; +88: structural key version (insert/delete/clear only)
    .dk_pad:   resq 2     ; +96..+111: pad to 112B (+16B GC hdr = 128B, 64B-aligned)
endstruc

DICT_FLAG_IC_SHARED     equ 1 ; dict has lock-free IC readers; mutators quiesce
DICT_FLAG_INST_PRIVATE  equ 2 ; private instance __dict__, traversed inline by owner

; The dict is CPython's compact layout: a sparse index array over a *dense*
; entry array appended in insertion order.  Iteration walks the dense array,
; which is why dict order is insertion order.  The unused tail of .entries is
; kept zeroed, so a walker that scans 0..capacity and skips key == 0 reads
; the same items in the same order without knowing about .dk_nentries.
DICT_IX_EMPTY equ -1
DICT_IX_DUMMY equ -2

; Dict entry
; An entry's state lives in .key and .hash rather than in a tag byte:
;   occupied  -> .key != 0
;   empty     -> .key == 0 and .hash == 0
;   tombstone -> .key == 0 and .hash == -1
; A key Value is never 0, and CPython's hash never returns -1 (it maps -1 to
; -2), so the three states are distinct and each test is an imm32 compare.
struc DictEntry
    .hash:      resq 1     ; +0:  cached hash of key (-1 marks a tombstone)
    .key:       resq 1     ; +8:  key Value (0 when not occupied)
    .value:     resq 1     ; +16: value Value
endstruc

DICT_ENTRY_SIZE equ DictEntry_size  ; 24
DICT_INIT_CAP   equ 8               ; initial hash-table slots for dict and set

; DICT_STAMP_VERSION dict, scratch -- give a dict a globally unique 64-bit
; dk_version drawn from 4096-version thread-local blocks reserved from
; dict_version_clock.  Scratch must be rax (dict_ver_refill returns in rax
; and preserves all other GPRs).
%macro DICT_STAMP_VERSION 2
    mov %2, [gs:ThreadState.ts_dict_ver]
    test %2, 0xFFF
    jnz %%fast
    extern dict_ver_refill
    call dict_ver_refill
%ifnidni %2, rax
    mov %2, rax
%endif
    jmp %%store
%%fast:
    inc %2
    mov [gs:ThreadState.ts_dict_ver], %2
%%store:
    mov [%1 + PyDictObject.dk_version], %2
%endmacro

; Same as DICT_STAMP_VERSION, also updating dk_keys_version (structural change:
; creation, key insert, key delete, clear, popitem, clone).  Value-only updates
; call DICT_STAMP_VERSION so LOAD_GLOBAL_BUILTIN caches stay valid.
%macro DICT_STAMP_KEYS_VERSION 2
    DICT_STAMP_VERSION %1, %2
    mov [%1 + PyDictObject.dk_keys_version], %2
%endmacro

; How far the hash is shifted down for each step of the probe recurrence,
; i = (i*5 + perturb + 1) & mask.  CPython's PERTURB_SHIFT, and Tim Peters'
; note that 4 and 6 were not significantly worse.
PERTURB_SHIFT   equ 5

; DICT_PROBE_NEXT slot, perturb, mask
%macro DICT_PROBE_NEXT 3
    shr %2, PERTURB_SHIFT
    lea %1, [%1 + %1*4 + 1]
    add %1, %2
    and %1, %3
%endmacro

; A set uses the same recurrence, and that is NOT what CPython does: its set
; walks LINEAR_PROBES (9) consecutive entries before each jump, on the
; argument that a set entry is a contiguous sixteen bytes so ten of them are
; two and a half prefetchable cache lines.  Measured here the run only costs.
; See src/pyo/set.asm's probe for the numbers and the reason.

ENTRY_TOMBSTONE_HASH equ -1

; Set / frozenset object (80 bytes; +16B GC header = 96B slab).
; The first seven fields (+0..+56) match PyDictObject so shared table-iteration
; helpers (tableiter_reduce_core, set_iter_next) address ob_size/capacity/entries
; uniformly.
; .set_finger is the pop() scan cursor hint (masked before use).
; .set_hash is a frozenset's cached hash (-1 until computed; mutable sets keep
; it at -1 so set_richcompare's O(1) inequality shortcut needs no type test).
struc PySetObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_size:       resq 1  ; +24: live element count
    .capacity:      resq 1  ; +32: hash table capacity (power of 2)
    .dk_version:    resq 1  ; +40: mutation version counter (for iter/reentrancy)
    .entries:       resq 1  ; +48: ptr to SetEntry[capacity] array
    .dk_tombstones: resq 1  ; +56: count of deleted (holed) entries
    .set_finger:    resq 1  ; +64: pop() scan cursor hint
    .set_hash:      resq 1  ; +72: frozenset cached hash (-1 = uncomputed)
endstruc

; A set entry mirrors DictEntry minus the value: hash at +0, key Value at +8.
SET_ENTRY_HASH equ 0
SET_ENTRY_KEY  equ 8
SET_ENTRY_SIZE equ 16           ; the two fields above, and nothing else

; Set-entry counterpart of ENTRY_CLASSIFY.
%macro SET_ENTRY_CLASSIFY 3     ; %1 = entry ptr, %2 = empty label, %3 = tombstone label
    cmp qword [%1 + SET_ENTRY_KEY], 0
    jne %%occupied
    cmp qword [%1 + SET_ENTRY_HASH], ENTRY_TOMBSTONE_HASH
    je %3
    jmp %2
%%occupied:
%endmacro

; Classify a dict or set entry during a probe.  Jumps to %2 when the slot was
; never used (probing can stop) and to %3 when it holds a tombstone (probing
; must continue); falls through when the slot is occupied.
%macro ENTRY_CLASSIFY 3         ; %1 = entry ptr, %2 = empty label, %3 = tombstone label
    cmp qword [%1 + DictEntry.key], 0
    jne %%occupied
    cmp qword [%1 + DictEntry.hash], ENTRY_TOMBSTONE_HASH
    je %3
    jmp %2
%%occupied:
%endmacro

; Function object
struc PyFuncObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .func_code:     resq 1  ; +24: ptr to code object
    .func_globals:  resq 1  ; +32: ptr to globals dict
    .func_name:     resq 1  ; +40: ptr to str object
    .func_defaults: resq 1  ; +48: ptr to defaults tuple or NULL
    .func_closure:  resq 1  ; +56: ptr to closure tuple or NULL
    .func_kwdefaults: resq 1 ; +64: ptr to kwdefaults dict or NULL
    .func_dict:     resq 1  ; +72: ptr to __dict__ or NULL (arbitrary attrs)
    .func_qualname: resq 1  ; +80: __qualname__, or NULL for co_qualname
    .func_doc:      resq 1  ; +88: __doc__, or NULL for co_consts[0].  Both are
                            ;      fields because CPython keeps them ON the
                            ;      function: f.__dict__ stays empty until
                            ;      something else is assigned, and
                            ;      functools.wraps sets exactly these two.
    ; +96: __annotations__.  MAKE_FUNCTION hands it over as a TUPLE of
    ; alternating name and value, which is what the compiler builds and what
    ; costs nothing when nobody asks; reading the attribute turns it into a
    ; dict and stores that back, so the conversion happens once.  NULL means
    ; the function was written without any, and reading it then makes an
    ; empty dict -- which CPython also stores, since `f.__annotations__['x']
    ; = int` has to stick.
    .func_annotations: resq 1
    .func_module:   resq 1  ; +104: __module__ once assigned, or NULL for the
                            ;      globals' __name__ -- a field, like __doc__,
                            ;      so functools.wraps and friends can set it
    .func_type_params: resq 1 ; +112: __type_params__ tuple or NULL (empty ())
endstruc

; Code object
struc PyCodeObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .co_argcount:       resd 1  ; +24
    .co_kwonlyargcount: resd 1  ; +28
    .co_nlocals:        resd 1  ; +32
    .co_stacksize:      resd 1  ; +36
    .co_flags:          resd 1  ; +40
    .co_nlocalsplus:    resd 1  ; +44
    .co_consts:         resq 1  ; +48: ptr to tuple
    .co_names:          resq 1  ; +56: ptr to tuple
    .co_localsplusnames: resq 1 ; +64: ptr to tuple
    .co_localspluskinds: resq 1 ; +72: ptr to bytes
    .co_filename:       resq 1  ; +80: ptr to str
    .co_name:           resq 1  ; +88: ptr to str
    .co_qualname:       resq 1  ; +96: ptr to str
    .co_exceptiontable: resq 1  ; +104: ptr to bytes
    .co_code_len:       resd 1  ; +112: bytecode length in bytes
    .co_posonlyargcount: resd 1 ; +116: positional-only arg count
    .co_firstlineno:    resd 1  ; +120: line of the `def`/module start
    .co_quickened:      resd 1  ; +124: 1 once code_quicken has run on co_code
    .co_linetable:      resq 1  ; +128: ptr to bytes (PEP 626 table) or NULL
    .co_monitoring:     resq 1  ; +136: PyCodeMonitoring* or NULL (PEP 669)
    .co_code:                   ; +144: bytecode (variable)
endstruc

; PEP 669 per-code monitoring state (attached lazily to PyCodeObject.co_monitoring)
MON_NUM_TOOLS            equ 6
MON_NUM_LOCAL_EVENTS     equ 10
MON_NUM_UNGROUPED_EVENTS equ 15
MON_NUM_EVENTS           equ 17
EVAL_HOOK_MONITOR_BIT    equ 4
EVAL_HOOK_MONITOR        equ 16

MON_EV_PY_START          equ 0
MON_EV_PY_RESUME         equ 1
MON_EV_PY_RETURN         equ 2
MON_EV_PY_YIELD          equ 3
MON_EV_CALL              equ 4
MON_EV_LINE              equ 5
MON_EV_INSTRUCTION       equ 6
MON_EV_JUMP              equ 7
MON_EV_BRANCH            equ 8
MON_EV_STOP_ITERATION    equ 9
MON_EV_RAISE             equ 10
MON_EV_EXCEPTION_HANDLED equ 11
MON_EV_PY_UNWIND         equ 12
MON_EV_PY_THROW          equ 13
MON_EV_RERAISE           equ 14
MON_EV_C_RETURN          equ 15
MON_EV_C_RAISE           equ 16

struc PyCodeMonitoring
    .local_tools:   resb 16     ; +0:  local_tools[0..9] = uint8 tool bitmask per local event
    .restart_gen:   resq 1      ; +16: matches global mon_restart_gen
    .dis_len:       resd 1      ; +24: instruction count (co_code_len >> 1)
    .local_active:  resd 1      ; +28: 1 if counted in mon_local_active_count
    .dis_line:      resq 1      ; +32: uint8[dis_len] or NULL (LINE disabled mask)
    .dis_instr:     resq 1      ; +40: uint8[dis_len] or NULL (INSTRUCTION disabled mask)
    .dis_other:     resq 1      ; +48: uint8[dis_len] or NULL (other local event disabled mask)
endstruc

; The compiler self-modifies nothing, but the *interpreter* does: op_load_global
; writes eight bytes of inline cache at [rbx+2..rbx+7] and op_compare_op reads
; byte [rbx+2].  Either can run on the last instruction of a code object, so the
; bytecode allocation carries a zeroed tail so those reads and writes stay
; inside it.  co_code_len still records the true length.
CODE_TAIL_PAD equ 8

; Arguments to code_new().  There are too many fields for the SysV register set,
; so they arrive in one struct.  code_new STEALS every object reference in here;
; build into a zeroed CodeSpec on the stack and call code_spec_clear() to
; release the lot on any error path.
struc CodeSpec
    .code_bytes:      resq 1  ; +0:  const uint8_t* (borrowed; copied inline)
    .code_len:        resq 1  ; +8:  length in bytes
    .consts:          resq 1  ; +16: PyTupleObject*        (stolen)
    .names:           resq 1  ; +24: PyTupleObject*        (stolen)
    .localsplusnames: resq 1  ; +32: PyTupleObject*        (stolen)
    .localspluskinds: resq 1  ; +40: PyBytesObject* or 0   (stolen)
    .filename:        resq 1  ; +48: PyStrObject*          (stolen)
    .name:            resq 1  ; +56: PyStrObject*          (stolen)
    .qualname:        resq 1  ; +64: PyStrObject*          (stolen)
    .exceptiontable:  resq 1  ; +72: PyBytesObject* or 0   (stolen)
    .linetable:       resq 1  ; +80: PyBytesObject* or 0   (stolen)
    .argcount:        resd 1  ; +88
    .posonlyargcount: resd 1  ; +92
    .kwonlyargcount:  resd 1  ; +96
    .nlocals:         resd 1  ; +100: len(varnames) -- the true count, not nlocalsplus
    .stacksize:       resd 1  ; +104
    .flags:           resd 1  ; +108
    .firstlineno:     resd 1  ; +112
    .pad0:            resd 1  ; +116
endstruc

; Module object
struc PyModuleObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .mod_name:    resq 1  ; +24: ptr to str
    .mod_dict:    resq 1  ; +32: ptr to module dict
endstruc

; Member descriptor object (for __slots__)
; PEP 585 generic alias: list[int].  _collections_abc takes GenericAlias from
; `type(list[int])`, and every annotation-bearing stdlib module needs it.
struc PyGenericAliasObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ga_origin: resq 1  ; +24: the type being subscripted (owned)
    .ga_args:   resq 1  ; +32: the argument, a tuple if it was one (owned)
    ; PEP 646's `*tuple[int, str]`: iterating a GenericAlias yields one item,
    ; a copy of it with this set.  It reprs with a leading star, answers
    ; __unpacked__ True, and is what an annotation of that shape holds.
    .ga_starred: resq 1 ; +40
endstruc

; A getset descriptor: a named pair of C accessors living in a type's dict.
; CPython exposes func.__code__, code.co_name and friends this way, and
; types.py takes GetSetDescriptorType from one of them.
struc PyGetSetDescrObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .gs_get:    resq 1  ; +24: C getter(self) -> Value, or 0
    .gs_set:    resq 1  ; +32: C setter(self, value) -> int, or 0
    .gs_name:   resq 1  ; +40: ptr to the name (PyStrObject*, owned)
    .gs_owner:  resq 1  ; +48: the type it was registered on, or 0 -- for the
                        ;      repr, which CPython words "<attribute 'real'
                        ;      of 'int' objects>"; borrowed, types are static
    .gs_flags:  resq 1  ; +56: GS_* below
endstruc

; A getset whose getter is a whole tp_getattr rather than one attribute's:
; it is called (self, gs_name) and answers from the name.  Twelve of
; memoryview's attributes, and every one of property's, super's and the two
; method wrappers', are already answered by such a function; without this each
; would need a thunk of its own whose only content is the name it passes on.
GS_NAMED    equ 1

; A getset that stands for a slot in the instance LAYOUT rather than for
; something the class chose to keep: __dict__ and __weakref__, which type_new
; puts in the dict of very nearly every class.
;
; It is a data descriptor like any other getset, and attr_is_data_descr still
; says so -- that is what makes `o.__dict__` find it ahead of a stray instance
; entry, and what keeps LOAD_ATTR_INSTANCE from specialising the name into a
; plain dict read.  But it is in EVERY class's dict, so COUNTING it in
; TYPE_FLAG_MRO_HAS_DATA_DESCR would set that bit process-wide and force the
; descriptor-first attribute order on every class in the tree -- the one thing
; typecache.asm exists to avoid.
;
; The names it carries cannot reach an instance dict by any ordinary route, so
; the instance-dict-first order is also the CORRECT order for them; only
; dict_has_data_descr, which is that cached over-approximation, skips it.
GS_LAYOUT   equ 2

; types.SimpleNamespace: attributes are the entries of a dict.
struc PySimpleNamespaceObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ns_dict:   resq 1  ; +24: the attribute dict (owned)
endstruc

; Read-only view of a mapping.  type.__dict__ is one of these in CPython,
; and types.py takes MappingProxyType from it.
struc PyMappingProxyObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .mp_mapping: resq 1 ; +24: the wrapped dict (owned)
endstruc

struc PyMemberDescrObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    ; The byte offset of the slot within an instance.  NEGATIVE for a slot at
    ; the instance's TAIL, which is where a str subclass's go; SLOT_ADDR is
    ; the one place that knows.
    .md_offset: resq 1  ; +24
    .md_name:   resq 1  ; +32: ptr to slot name (PyStrObject*, owned)
    ; The class it was built for, borrowed -- the type owns the dict that
    ; owns this.  Only the repr reads it: "<member 'x' of 'S' objects>".
    .md_owner:  resq 1  ; +40
    .md_nullable: resq 1 ; 0 = T_OBJECT_EX, 1 = nullable T_OBJECT, 2 = readonly T_DOUBLE
    .md_doc:    resq 1  ; +56: optional C string docstring ptr, or 0
endstruc

; Class instance object
struc PyInstanceObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .inst_dict:   resq 1  ; +24: ptr to instance __dict__
endstruc

; Int subclass instance (class MyInt(int): ...)
struc PyIntSubclassObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .inst_dict:   resq 1  ; +24: ptr to instance __dict__
    .int_value:   resq 1  ; +32: the wrapped integer, as a Value
endstruc

; Iterator objects
struc PyListIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .it_seq:    resq 1    ; +24: ptr to list
    .it_index:  resq 1    ; +32: current index
endstruc

struc PyTupleIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .it_seq:    resq 1
    .it_index:  resq 1
endstruc

struc PyStrIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .it_seq:    resq 1    ; +24: ptr to str
    .it_index:  resq 1    ; +32: current byte index
endstruc

struc PyDictIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .it_dict:    resq 1    ; +24: ptr to dict
    .it_index:   resq 1    ; +32: current entry index
    .it_kind:    resq 1    ; +40: 0=keys, 1=values, 2=items
    .it_version: resq 1    ; +48: dict's ob_size when iteration began (CPython's
                           ;      di_used); detects size changes during iteration
                           ;      without rejecting in-place value rebinds
endstruc

struc PyDictViewObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .dv_dict:   resq 1    ; +24: ptr to dict (INCREF'd)
    .dv_kind:   resq 1    ; +32: 0=keys, 1=values, 2=items
endstruc

; A range holds its three bounds twice: as raw int64s, which every operation
; on an ordinary range uses, and as Values, which are what the bounds really
; are.  CPython's are objects, so `range(1 << 1000)` is an ordinary range
; there; the int64s cannot hold that, and .wide says so.  Every operation
; checks .wide and takes a slower path built on the Values when it is set.
; The three Values are OWNED references -- a wide bound is a heap int.
struc PyRangeObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .start:     resq 1    ; +24: start value (raw i64), exact unless .wide
    .stop:      resq 1    ; +32: stop value (raw i64), exact unless .wide
    .step:      resq 1    ; +40: step value (raw i64), exact unless .wide
    .vstart:    resq 1    ; +48: the same three as Values, always exact
    .vstop:     resq 1    ; +56
    .vstep:     resq 1    ; +64
    .wide:      resq 1    ; +72: 1 when a bound does not fit an int64
endstruc

struc PyRangeIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .it_current: resq 1   ; +24: current value
    .it_stop:    resq 1   ; +32: stop value
    .it_step:    resq 1   ; +40: step value
endstruc

; The iterator over a range whose bounds do not fit an int64.  CPython has a
; second type for exactly this case and calls it longrange_iterator, and
; type(iter(range(1 << 1000))) is how a program can tell.  The three fields
; are owned Values, and .it_len counts DOWN, as CPython's does: a wide range
; has no int64 length to compare against.
struc PyLongRangeIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .it_current: resq 1   ; +24: the next value to yield
    .it_step:    resq 1   ; +32
    .it_len:     resq 1   ; +40: how many are left
endstruc

struc PyBytesIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .it_seq:    resq 1    ; +24: ptr to bytes obj
    .it_index:  resq 1    ; +32: current index
endstruc

; Slice object
struc PySliceObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .start:       resq 1    ; +24: Value
    .stop:        resq 1    ; +32: Value
    .step:        resq 1    ; +40: Value
endstruc

; Cell object (for closures)
struc PyCellObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ob_ref:    resq 1    ; +24: contained Value (0 if empty)
endstruc

; super object (src/pyo/super.asm).  CPython's three fields, and the same
; names for them: __thisclass__ is where the MRO search starts FROM, __self__
; is the instance the result binds to, and __self_class__ is whose MRO is
; searched.  The third is not redundant -- it is the whole point of super in a
; diamond, where the class after B in type(self).__mro__ is a sibling of B and
; not one of its bases at all.
struc PySuperObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .su_type:     resq 1  ; +24: __thisclass__, owned
    .su_obj:      resq 1  ; +32: __self__, owned, or 0 for super(B)
    .su_obj_type: resq 1  ; +40: __self_class__, owned, or 0
endstruc

; Bound method
struc PyMethodObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .im_func:   resq 1    ; +24: function
    .im_self:   resq 1    ; +32: instance
endstruc

; StaticMethod wrapper (descriptor)
struc PyStaticMethodObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .sm_callable: resq 1  ; +24: wrapped function
    .sm_dict:     resq 1  ; +32: optional instance __dict__ (lazy)
endstruc

; ClassMethod wrapper (descriptor)
struc PyClassMethodObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .cm_callable: resq 1  ; +24: wrapped function
    .cm_dict:     resq 1  ; +32: optional instance __dict__ (lazy)
endstruc

; Property descriptor
struc PyPropertyObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .prop_get:    resq 1  ; +24: fget function or NULL
    .prop_set:    resq 1  ; +32: fset function or NULL
    .prop_del:    resq 1  ; +40: fdel function or NULL
    .prop_doc:    resq 1  ; +48: __doc__, a str or NULL (writable attribute)
    .prop_name:   resq 1  ; +56: attribute name, a str or NULL (set via
                          ;      __set_name__ for Python 3.12 error messages)
    .prop_getter_doc: resq 1 ; +64: 1 if prop_doc came from fget.__doc__
endstruc

; Generator object
struc PyGenObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .gi_frame:  resq 1    ; +24: suspended frame
    .gi_running: resq 1   ; +32: 1 if currently executing
    .gi_code:   resq 1    ; +40: code object
    .gi_name:   resq 1    ; +48: name string
    .gi_return_value: resq 1 ; +56: return Value (for StopIteration.value)
    ; PEP 525's hooks, for an ASYNC generator only.  The firstiter hook fires
    ; once, the first time the generator is used, and the finalizer is
    ; snapshotted at that same moment -- so a generator collected after its
    ; event loop has moved on is still closed by the loop that started it,
    ; which is what CPython's ag_origin_or_finalizer does.
    .ag_hooks_done: resq 1   ; +64: 1 once firstiter has fired
    .ag_finalizer: resq 1    ; +72: the finalizer that was installed then, owned
    ; 1 once the body has been entered at least once.  gi_suspended is the
    ; difference between a generator stopped at a yield and one that has
    ; never run, and instr_ptr cannot tell them apart: it is non-zero for
    ; both and zero only once the generator is finished.
    .gi_started: resq 1      ; +80
endstruc

; File object (for sys.stdout, sys.stderr, sys.stdin)
; The buffer is what makes a redirected stdout arrive in blocks rather than a
; write per print(), which is CPython's behaviour and is observable: a program
; writing to both streams through a pipe sees ALL of its print() output after
; everything on stderr, because only one of the two is buffered.
FILE_BUFSZ equ 8192

struc PyFileObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .file_fd:     resq 1  ; +24: OS file descriptor
    .file_name:   resq 1  ; +32: name string ('<stdout>' etc)
    .file_mode:   resq 1  ; +40: mode string ('w', 'r')
    .file_buffered: resq 1 ; +48: 1 = accumulate; 0 = one write per call
    .file_len:    resq 1  ; +56: bytes waiting in .file_buf
    .file_buf:    resb FILE_BUFSZ  ; +64
    ; The binary half this stream is a text layer over, built on first ask and
    ; kept.  sys.stdout is this object rather than a Python TextIOWrapper, so
    ; `sys.stdout.buffer` has nothing to hand back until something builds one;
    ; making it eagerly would mean importing _io at start-up, which costs
    ; 1.1 ms -> 2.9 ms on EVERY run.  Built lazily, only a program that asks
    ; pays.
    .file_binary: resq 1  ; owned, or 0
    ; Set by close(), checked by `closed` and by every I/O operation so closed
    ; streams raise ValueError immediately instead of writing to a closed fd.
    .file_closed: resq 1
endstruc

; _io.FileIO.  Begins with PyInstanceObject's layout (PyObject + inst_dict), because FileIO
; is a heaptype built with type_from_parts over _RawIOBase: instance_new
; allocates tp_basicsize and zero-fills, so the fields below start where the
; base's layout ends and cost nothing but a patched tp_basicsize.
struc PyFileIOObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .inst_dict:   resq 1  ; +24: the tp_dictoffset _RawIOBase hands down
    .fio_fd:      resq 1  ; +32: the descriptor, meaningless unless FIO_OPEN
    .fio_flags:   resq 1  ; +40
    .fio_name:    resq 1  ; +48: the name as given, a Value -- an adopted
                          ;      descriptor makes it an int, not a str
    .fio_blksize: resq 1  ; +56: st_blksize, what readall() grows by
    .fio_mode:    resq 1  ; +64: the mode string, strong
endstruc

FIO_OPEN      equ 0x01
FIO_READABLE  equ 0x02
FIO_WRITABLE  equ 0x04
FIO_APPENDING equ 0x08
FIO_CREATED   equ 0x10
FIO_CLOSEFD   equ 0x20
; Whether seekability has been asked yet, and the answer.  One lseek settles
; it, and a pipe must answer False rather than raising every time.
FIO_SEEK_KNOWN equ 0x40
FIO_SEEKABLE   equ 0x80

; _io.BytesIO.  Laid out like PyFileIOObject and for the same reason: a
; heaptype over _BufferedIOBase whose tp_basicsize is patched, so the fields
; below sit past the instance header the base hands down.
struc PyBytesIOObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .inst_dict:   resq 1  ; +24
    .bio_buf:     resq 1  ; +32: the storage, or 0 once closed
    .bio_size:    resq 1  ; +40: bytes written, which is what getvalue returns
    .bio_cap:     resq 1  ; +48: bytes allocated
    .bio_pos:     resq 1  ; +56: the read/write cursor
    .bio_exports: resq 1  ; +64: live getbuffer() views, which block a resize
endstruc

; Async task object (for event loop)
struc AsyncTask
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .coro:         resq 1  ; +24: PyGenObject* (coroutine)
    .result:       resq 1  ; +32: result Value
    .pad_result:   resq 1  ; +40: alignment / reserved
    .exception:    resq 1  ; +48: exception or NULL
    ; +56 must line up with PyGenObject.gi_return_value: op_send reads that
    ; offset on whatever object a coroutine yielded, a task included.
    .send_value:   resq 1  ; +56: Value to send on next resume
    .pad_send:     resq 1  ; +64: alignment / reserved
    .done:         resd 1  ; +72: 0=pending, 1=done
    .cancelling:   resd 1  ; +76: 1=cancel requested
    .n_waiters:    resd 1  ; +80: number of waiters
    ; Non-zero while this task is in the ready queue.  Prevents duplicate
    ; enqueueing, which would overwrite .next and truncate the queue.
    .queued:       resd 1  ; +84
    .waiters:      resq 1  ; +88: ptr to AsyncTask*[] array
    .waiters_cap:  resd 1  ; +96: waiters array capacity
    .pad2:         resd 1  ; +100
    .next:         resq 1  ; +104: ready queue linkage
    .ts_sec:       resq 1  ; +112: timespec seconds (for uring timeout SQE)
    .ts_nsec:      resq 1  ; +120: timespec nanoseconds
endstruc

; Sleep awaitable object (for asyncio.sleep)
; The awaitable _asynciocore.wait_fd() hands back: it yields the IO_WAIT
; sentinel once, which suspends the running task on the descriptor, and is
; exhausted after that.  The Python stream layer is built on it.
struc IOWaitAwaitable
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .fd_events:  resq 1  ; +24: fd | (poll mask << 32), the sentinel payload
    .yielded:    resd 1  ; +32: 0 = not yet, 1 = done
    .pad:        resd 1  ; +36
endstruc

struc SleepAwaitable
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .delay_ns:  resq 1  ; +24
    .yielded:   resd 1  ; +32: 0=not yet, 1=done
    .pad:       resd 1  ; +36
endstruc

; asyncio.gather()'s awaitable.
;
; Waits on each already-enqueued task in turn while all tasks run concurrently
; on the event loop; the order only determines which result is collected first.
;
; +56 must line up with PyGenObject.gi_return_value: op_send reads that offset
; on the exhaustion path, the same reason WaitForAwaitable does.
struc GatherAwaitable
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    ; A plain ap_malloc'd AsyncTask*[], each entry owned, NOT a list: this
    ; object is not GC-visible, and a collection that ran while only this
    ; field referenced a list freed it under us.  Tasks are not collectable,
    ; so raw pointers to them are safe -- the same reason WaitForAwaitable
    ; keeps its inner_task raw.
    .ga_tasks:        resq 1  ; +24
    .ga_count:        resq 1  ; +32: how many
    .ga_index:        resq 1  ; +40: the task being waited on
    .ga_flags:        resq 1  ; +48: 1 = return_exceptions
    .gi_return_value: resq 1  ; +56: the results list, as a Value
    .ga_state:        resq 1  ; +64: 0 running, 1 finished
endstruc

; WaitFor awaitable object (for asyncio.wait_for)
struc WaitForAwaitable
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .inner_task:      resq 1  ; +24: AsyncTask* being waited on
    .timeout_ns:      resq 1  ; +32: timeout in nanoseconds
    .state:           resd 1  ; +40: 0=init, 1=yielded, 2=done
    .pad:             resd 1  ; +44
    ; +48 is reserved padding so gi_return_value below aligns at +56 with
    ; PyGenObject.gi_return_value, which op_send reads generically on exhaustion.
    .unused:          resq 1  ; +48
    .gi_return_value: resq 1  ; +56: result Value (matches PyGenObject offset)
endstruc

; ReadAwaitable — awaitable for stream.read(n)
struc ReadAwaitable
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .fd:        resd 1  ; +24: socket fd
    .nbytes:    resd 1  ; +28: bytes to read
    .yielded:   resd 1  ; +32: 0=not yet, 1=done
    .pad:       resd 1  ; +36
endstruc

; WriteAwaitable — awaitable for stream.write(data)
struc WriteAwaitable
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .fd:        resd 1  ; +24: socket fd
    .pad1:      resd 1  ; +28
    .data:      resq 1  ; +32: string Value (INCREF'd)
    .yielded:   resd 1  ; +40: 0=not yet, 1=done
    .pad2:      resd 1  ; +44
endstruc

; DrainAwaitable — awaitable for stream.drain()
struc DrainAwaitable
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .fd:        resd 1  ; +24: socket fd
    .yielded:   resd 1  ; +28: 0=not yet, 1=done
endstruc

; AsyncGenASend — wrapper returned by async_gen.__anext__()
; SEND/tp_iternext on this object resumes the async gen.
; Layout must keep gi_return_value at +56 because op_send reads that offset
; from the receiver on exhaustion.
;; The box CALL_INTRINSIC_1 INTRINSIC_ASYNC_GEN_WRAP puts around a value an
;; async generator yields.  An async generator's frame yields for two different
;; reasons -- an item for its consumer, and an `await` passing through to the
;; event loop -- and this box is the only thing that tells them apart.
struc AsyncGenWrapped
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .agw_value:     resq 1  ; +24: the wrapped Value, owned
endstruc

; _asyncio.Future — native asyncio Future object (heaptype over object).
; Begins with PyInstanceObject's header (PyObject BRC header + inst_dict)
; so type_from_parts's tp_dictoffset=24 and subclass __slots__/__dict__ work
; identically to _io.FileIO and _io.BytesIO.
FUT_STATE_PENDING   equ 0
FUT_STATE_CANCELLED equ 1
FUT_STATE_FINISHED  equ 2

struc PyFutureObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .inst_dict:          resq 1  ; +24: instance __dict__ (tp_dictoffset = 24)
    .fut_loop:           resq 1  ; +32: event loop (owned Value, 0 = uninitialized)
    .fut_callback0:      resq 1  ; +40: first done callback (owned Value, or 0)
    .fut_context0:       resq 1  ; +48: first callback context (owned Value, or 0)
    .fut_callbacks:      resq 1  ; +56: list of (cb, ctx) tuples for 2nd+ (owned, or 0)
    .fut_exception:      resq 1  ; +64: exception (owned Value, or 0)
    .fut_exception_tb:   resq 1  ; +72: saved traceback (owned Value, or 0)
    .fut_result:         resq 1  ; +80: result (owned Value, or 0)
    .fut_source_tb:      resq 1  ; +88: source traceback list (owned Value, or 0)
    .fut_cancel_msg:     resq 1  ; +96: cancel message (owned Value, or 0)
    .fut_cancelled_exc:  resq 1  ; +104: saved CancelledError (owned Value, or 0)
    .fut_state:          resd 1  ; +112: FUT_STATE_*
    .fut_log_tb:         resd 1  ; +116: 1 if unretrieved exception should be logged
    .fut_blocking:       resd 1  ; +120: 1 if _asyncio_future_blocking is True
    .fut_pad:            resd 1  ; +124: alignment pad (total 128)
endstruc

; _asyncio.Task — native asyncio Task, subclassing _asyncio.Future.
; Prefix matches PyFutureObject byte-for-byte so every Future method works
; directly on Task instances and Task subclasses.
struc PyTaskObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .inst_dict:          resq 1  ; +24
    .fut_loop:           resq 1  ; +32
    .fut_callback0:      resq 1  ; +40
    .fut_context0:       resq 1  ; +48
    .fut_callbacks:      resq 1  ; +56
    .fut_exception:      resq 1  ; +64
    .fut_exception_tb:   resq 1  ; +72
    .fut_result:         resq 1  ; +80
    .fut_source_tb:      resq 1  ; +88
    .fut_cancel_msg:     resq 1  ; +96
    .fut_cancelled_exc:  resq 1  ; +104
    .fut_state:          resd 1  ; +112
    .fut_log_tb:         resd 1  ; +116
    .fut_blocking:       resd 1  ; +120
    .fut_pad:            resd 1  ; +124
    .task_fut_waiter:    resq 1  ; +128: awaited Future (owned Value, or 0)
    .task_coro:          resq 1  ; +136: wrapped coroutine (owned Value, or 0)
    .task_name:          resq 1  ; +144: name str or int counter (owned Value, or 0)
    .task_context:       resq 1  ; +152: contextvars.Context (owned Value, or 0)
    .task_must_cancel:   resd 1  ; +160: 1 if next step must throw CancelledError
    .task_log_destroy:   resd 1  ; +164: 1 if pending task logs on __del__
    .task_num_cancels:   resd 1  ; +168: cancellation request count
    .task_pad:           resd 1  ; +172: alignment pad (total 176)
endstruc

; _asyncio.FutureIter — iterator returned by Future.__await__ / Future.__iter__.
; gi_return_value sits at +56 (matching PyGenObject.gi_return_value) so op_send
; and builtin_next_fn read the Future's result directly when tp_iternext exhausts.
struc PyFutureIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .fi_future:          resq 1  ; +24: PyFutureObject* (owned, 0 once exhausted/closed)
    .fi_pad1:            resq 1  ; +32
    .fi_pad2:            resq 1  ; +40
    .fi_pad3:            resq 1  ; +48
    .gi_return_value:    resq 1  ; +56: result Value for op_send exhaustion (owned, or 0)
endstruc                         ; 64 bytes

; coroutine_wrapper — iterator returned by coroutine.__await__().
; gi_return_value sits at +56 so op_send and builtin_next_fn read the wrapped
; coroutine's return value directly when tp_iternext exhausts.
struc PyCoroWrapperObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .cw_coro:            resq 1  ; +24: PyGenObject* (owned)
    .cw_pad1:            resq 1  ; +32
    .cw_pad2:            resq 1  ; +40
    .cw_pad3:            resq 1  ; +48
    .gi_return_value:    resq 1  ; +56: return Value (owned, or 0)
endstruc                         ; 64 bytes

; _asyncio.TaskStepMethWrapper — callable scheduled via loop.call_soon for Task._step
struc PyTaskStepWrapperObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .sw_task:            resq 1  ; +24: PyTaskObject* (owned)
    .sw_arg:             resq 1  ; +32: exception Value or 0 (owned)
    .sw_eager:           resq 1  ; +40: 1 when invoked from eager_start (skips enter/leave)
endstruc                         ; 48 bytes

; Callable bound wrapper for Task._wakeup (used in add_done_callback)
struc PyTaskWakeupObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .tw_task:            resq 1  ; +24: PyTaskObject* (owned)
endstruc                         ; 32 bytes

struc AsyncGenASend
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .ags_gen:       resq 1  ; +24: pointer to async generator (INCREF'd)
    .ags_state:     resd 1  ; +32: 0=initial, 1=yielded, 2=closed
    .ags_aclose:    resd 1  ; +36: 1 when this athrow came from aclose() rather
                            ;      than athrow(exc).  CPython tells them apart
                            ;      by whether agt_args is NULL, which it never
                            ;      clears; ags_sendval IS cleared when the throw
                            ;      is delivered, so the mode needs its own word
    .ags_sendval:   resq 1  ; +40: the Value asend.send() will resume with,
                            ;      owned, 0 for None
    .ags_started:   resd 1  ; +48: athrow only -- 1 once the throw has been
                            ;      delivered, so a later drive resumes instead
    .pad2:          resd 1  ; +52
    .gi_return_value: resq 1 ; +56: yielded Value (for SEND exhaustion path)
endstruc

; Sentinel values

;; ============================================================================
;; Type objects: PyTypeObject and the three method tables
;; ============================================================================

; Type object layout
struc PyTypeObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .tp_name:        resq 1  ; +24  ptr to C string
    .tp_basicsize:   resq 1  ; +32
    .tp_dealloc:     resq 1  ; +40  function ptr
    .tp_repr:        resq 1  ; +48  function ptr
    .tp_str:         resq 1  ; +56  function ptr (defaults to tp_repr if NULL)
    .tp_hash:        resq 1  ; +64  function ptr
    .tp_call:        resq 1  ; +72  function ptr
    .tp_getattr:     resq 1  ; +80  function ptr
    .tp_setattr:     resq 1  ; +88  function ptr
    .tp_richcompare: resq 1  ; +96  function ptr
    .tp_iter:        resq 1  ; +104  function ptr
    .tp_iternext:    resq 1  ; +112 function ptr
    .tp_init:        resq 1  ; +120 function ptr
    .tp_new:         resq 1  ; +128 function ptr
    .tp_as_number:   resq 1  ; +136 ptr to number methods or NULL
    .tp_as_sequence: resq 1  ; +144 ptr to sequence methods or NULL
    .tp_as_mapping:  resq 1  ; +152 ptr to mapping methods or NULL
    .tp_base:        resq 1  ; +160 ptr to base type
    .tp_dict:        resq 1  ; +168 ptr to type's __dict__
    .tp_mro:         resq 1  ; +176 ptr to MRO tuple
    .tp_flags:       resq 1  ; +184
    .tp_bases:       resq 1  ; +192 ptr to bases tuple
    .tp_traverse:    resq 1  ; +200 GC traverse function ptr
    .tp_clear:       resq 1  ; +208 GC clear function ptr
    ; Byte offset of the instance __dict__ within an instance, or 0 for a
    ; type whose instances have none (always 0 for static types).
    .tp_dictoffset:  resq 1  ; +216
    ; How many __slots__ words live at the TAIL of an instance, past the data
    ; and past the tail dict word.  Only a str/bytes subclass has any: it keeps
    ; its data inline, so there is no fixed offset past the header to lay a
    ; slot at.  The count is cumulative, so a subclass's own slots start at its
    ; base's count, and a member descriptor addresses one with a NEGATIVE
    ; md_offset.  Zero for every other type.
    .tp_tailslots:   resq 1  ; +224
    ; Pointer to PyBufferProcs (bf_getbuffer, bf_releasebuffer), or 0 when the
    ; type does not support the buffer protocol.
    .tp_as_buffer:   resq 1  ; +232
    ; Monotonic 32-bit type attribute version (0 = unversioned).  Separate from
    ; tp_flags so version bumps and flag updates never contend or race.
    .tp_version:     resd 1  ; +240
    .tp_ver_pad:     resd 1  ; +244
endstruc

TYPE_OBJECT_SIZE equ PyTypeObject_size

; Heap-type extension layout: PyTypeObject followed by two heap-only qwords
; (structseq descriptor at +PyTypeObject_size and __qualname__ at +8).
struc PyHeapType
    .ht_type:      resb PyTypeObject_size
    .ht_structseq: resq 1
    .ht_qualname:  resq 1
endstruc

HT_QUALNAME         equ PyHeapType.ht_qualname
HEAPTYPE_ALLOC_SIZE equ PyHeapType_size

; Number methods structure
struc PyNumberMethods
    .nb_add:           resq 1  ; +0
    .nb_subtract:      resq 1  ; +8
    .nb_multiply:      resq 1  ; +16
    .nb_remainder:     resq 1  ; +24
    .nb_divmod:        resq 1  ; +32
    .nb_power:         resq 1  ; +40
    .nb_negative:      resq 1  ; +48
    .nb_positive:      resq 1  ; +56
    .nb_absolute:      resq 1  ; +64
    .nb_bool:          resq 1  ; +72
    .nb_invert:        resq 1  ; +80
    .nb_lshift:        resq 1  ; +88
    .nb_rshift:        resq 1  ; +96
    .nb_and:           resq 1  ; +104
    .nb_xor:           resq 1  ; +112
    .nb_or:            resq 1  ; +120
    .nb_int:           resq 1  ; +128
    .nb_float:         resq 1  ; +136
    .nb_floor_divide:  resq 1  ; +144
    .nb_true_divide:   resq 1  ; +152
    .nb_index:         resq 1  ; +160
    ; Inplace slots (used by NB_INPLACE_* opcodes)
    .nb_iadd:          resq 1  ; +168
    .nb_isub:          resq 1  ; +176
    .nb_imul:          resq 1  ; +184
    .nb_irem:          resq 1  ; +192
    .nb_ipow:          resq 1  ; +200
    .nb_ilshift:       resq 1  ; +208
    .nb_irshift:       resq 1  ; +216
    .nb_iand:          resq 1  ; +224
    .nb_ixor:          resq 1  ; +232
    .nb_ior:           resq 1  ; +240
    .nb_ifloor_divide: resq 1  ; +248
    .nb_itrue_divide:  resq 1  ; +256
    ; Matrix multiplication (@ and @= operators).
    .nb_matmul:        resq 1  ; +264
    .nb_imatmul:       resq 1  ; +272
endstruc

; Sequence methods structure
struc PySequenceMethods
    .sq_length:        resq 1  ; +0
    .sq_concat:        resq 1  ; +8
    .sq_repeat:        resq 1  ; +16
    .sq_item:          resq 1  ; +24
    .sq_ass_item:      resq 1  ; +32
    .sq_contains:      resq 1  ; +40
    .sq_inplace_concat: resq 1 ; +48
    .sq_inplace_repeat: resq 1 ; +56
endstruc

; Mapping methods structure
struc PyMappingMethods
    .mp_length:        resq 1  ; +0
    .mp_subscript:     resq 1  ; +8
    .mp_ass_subscript: resq 1  ; +16
endstruc

; Linux x86-64 `struct stat`, as filled by stat/lstat/fstat syscalls.
;
; st_mode, st_uid, and st_gid are 32-bit -- always read them with 32-bit loads
; so the neighbouring field is not ORed in.
struc StatBuf
    .st_dev:        resq 1  ; +0
    .st_ino:        resq 1  ; +8
    .st_nlink:      resq 1  ; +16
    .st_mode:       resd 1  ; +24  (32-bit)
    .st_uid:        resd 1  ; +28  (32-bit)
    .st_gid:        resd 1  ; +32  (32-bit)
    .st_pad0:       resd 1  ; +36
    .st_rdev:       resq 1  ; +40
    .st_size:       resq 1  ; +48
    .st_blksize:    resq 1  ; +56
    .st_blocks:     resq 1  ; +64
    .st_atime:      resq 1  ; +72
    .st_atime_ns:   resq 1  ; +80
    .st_mtime:      resq 1  ; +88
    .st_mtime_ns:   resq 1  ; +96
    .st_ctime:      resq 1  ; +104
    .st_ctime_ns:   resq 1  ; +112
    .st_unused:     resq 3  ; +120
endstruc                    ; 144 bytes

; open() flags from Linux <fcntl.h>.
O_RDONLY    equ 0o0
O_WRONLY    equ 0o1
O_RDWR      equ 0o2
O_ACCMODE   equ 0o3
O_CREAT     equ 0o100
O_EXCL      equ 0o200
O_NOCTTY    equ 0o400
O_TRUNC     equ 0o1000
O_APPEND    equ 0o2000
O_NONBLOCK  equ 0o4000
O_DIRECTORY equ 0o200000
O_NOFOLLOW  equ 0o400000
O_CLOEXEC   equ 0o2000000
; O_TMPFILE is two bits, and both of them: Linux spells it
; __O_TMPFILE | O_DIRECTORY so that an old kernel, which honours only
; the directory bit, refuses the open rather than creating a file.
__O_TMPFILE equ 0o20000000
O_TMPFILE   equ __O_TMPFILE | O_DIRECTORY

; access() modes
F_OK equ 0
X_OK equ 1
W_OK equ 2
R_OK equ 4

; lseek() whence
SEEK_SET equ 0
SEEK_CUR equ 1
SEEK_END equ 2

; st_mode's file-type field, and the mask that selects it.
S_IFMT   equ 0o170000
S_IFSOCK equ 0o140000
S_IFLNK  equ 0o120000
S_IFREG  equ 0o100000
S_IFBLK  equ 0o060000
S_IFDIR  equ 0o040000
S_IFCHR  equ 0o020000
S_IFIFO  equ 0o010000

; linux_dirent64, the record getdents64 writes.  d_reclen is the stride to the
; next record and is TWO bytes: a 64-bit read of it ORs in d_type and five
; bytes of the name, which is exactly the multi-gigabyte-memcpy bug CLAUDE.md
; records.  lint.py derives widths from `resd` and so does not catch a `resw`.
; posix.DirEntry -- one directory entry, as scandir() hands it back.  It keeps
; what getdents64 already told us (the name and d_type) so the ordinary
; is_dir()/is_file() questions cost no syscall at all, which is the whole point
; of scandir over listdir + stat.
struc PyDirEntryObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .de_name:   resq 1      ; +24: PyStrObject*, owned
    .de_path:   resq 1      ; +32: PyStrObject*, owned -- the scandir argument
                            ;      joined to the name, which is what .path is
    .de_type:   resq 1      ; +40: d_type from the dirent, DT_UNKNOWN if the
                            ;      filesystem did not say
    .de_ino:    resq 1      ; +48: d_ino, what .inode() answers
    .de_dirfd:  resq 1      ; +56: dir_fd from scandir(fd), or -100 (AT_FDCWD)
endstruc

; The iterator scandir() returns.  It holds the entries it has already built --
; the directory is read in one pass, where CPython reads it lazily -- and a
; context manager's close() drops them.
struc PyScandirIterObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .sd_list:   resq 1      ; +24: PyListObject* of DirEntry, owned; 0 = closed
    .sd_index:  resq 1      ; +32
endstruc

struc LinuxDirent64
    .d_ino:    resq 1   ; +0
    .d_off:    resq 1   ; +8
    .d_reclen: resw 1   ; +16  (16-bit -- the stride)
    .d_type:   resb 1   ; +18
    .d_name:            ; +19, NUL-terminated
endstruc

; Linux's `struct utsname`: six fixed 65-byte NUL-terminated fields.  os.uname()
; exposes the first five; the sixth, domainname, is a GNU extension CPython
; does not report.
UTSNAME_FIELD equ 65
UTSNAME_SIZE  equ 65 * 6

; ioctl request numbers
TCGETS equ 0x5401

; fcntl commands, for the close-on-exec flag os.set_inheritable moves
F_GETFD    equ 1
F_SETFD    equ 2
FD_CLOEXEC equ 1

; d_type values
DT_UNKNOWN equ 0
DT_FIFO    equ 1
DT_CHR     equ 2
DT_DIR     equ 4
DT_BLK     equ 6
DT_REG     equ 8
DT_LNK     equ 10
DT_SOCK    equ 12

; waitpid() options, and the encoding of the status word it fills in.
WNOHANG   equ 1
WUNTRACED equ 2
WCONTINUED equ 8

; A struct sequence: a tuple whose entries are also named (os.stat_result,
; sys.version_info).  The descriptor hangs off the end of the type -- one
; qword just past PyTypeObject -- so tp_getattr, tp_repr and tp_dealloc can
; each find their own from the instance's type instead of needing a thunk.
struc StructSeqField
    .name:  resq 1          ; +0: NUL-terminated C string
    .index: resq 1          ; +8: below n_in_sequence => ob_item[index];
endstruc                    ;     at or above it => the (index - n) tail slot

struc StructSeqDesc
    .n_in_sequence: resq 1  ; +0: the tuple's length, NOT the field count
    .n_fields:      resq 1  ; +8: including the named-only tail
    .fields:        resq 1  ; +16: -> StructSeqField[n_fields]
endstruc

; The descriptor's offset within a struct-sequence type object.
STRUCTSEQ_DESC equ PyHeapType.ht_structseq

; One row of builtin_module_table (src/modtable.asm): a module compiled into
; the interpreter.  Both sys.modules and sys.builtin_module_names are built
; from it, so the two cannot drift apart again.
struc BuiltinModule
    .name:      resq 1      ; +0: NUL-terminated C string
    .create_fn: resq 1      ; +8: PyObject *(*)(void), or 0 when import_init
endstruc                    ;     wires that module some other way

; The row count is computed in src/modtable.asm as builtin_module_count so it
; stays in sync with the table automatically.

; Type flags
; The direct-subclass side table's per-base record, in src/pyo/subclasses.asm.
; The table itself is private to that file; the layout is here because
; type_refresh_getattribute_flag walks it to push an inherited answer down.
struc SubList
    .count:    resq 1
    .capacity: resq 1
    .items:    resq 1       ; ap_malloc'd PyTypeObject*[capacity]
endstruc

TYPE_FLAG_HEAPTYPE     equ 0x0001
TYPE_FLAG_BASETYPE     equ 0x0002
TYPE_FLAG_HAVE_GC      equ 0x0004
; Some type in this type's MRO defines a __getattribute__ of its own.  Negative
; sense on purpose: object supplies one that every class inherits, so "has an
; entry" is true everywhere and useless -- what instance_getattr needs to know
; is whether the entry is anything OTHER than object's.
;
; Avoids a full MRO walk on every instance attribute access.  Computed at
; class creation and refreshed down the subclass tree by type_setattr whenever
; a type dict in the MRO is modified.
TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN equ 0x0008
; Some type in this type's MRO keeps a DATA descriptor -- a property, a
; __slots__ member, a getset, or anything whose own type defines __set__ or
; __delete__ -- in its dict.
;
; A data descriptor outranks the instance dict, and a non-data one does not.
; Resolving that needs the MRO consulted BEFORE the instance dict, which is
; the opposite of the order that is fast: an ordinary `self.x` wants the
; instance dict hit on the first lookup.  The bit says which order is correct,
; so a class with no data descriptors -- almost all of them -- keeps the fast
; one.  Maintained beside TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN.
TYPE_FLAG_MRO_HAS_DATA_DESCR equ 0x0010
TYPE_FLAG_BUILTIN_FUNC equ 0x0020
; Set lazily on ob_type->tp_flags when weakref_make attaches a weakref to an
; instance of this type (and propagated across __class__ assignment).  Lets
; obj_dealloc skip weakref_clear_for for every type that has never been
; weak-referenced (including all non-weakrefable builtins: tuple, str, slice,
; int, float, dict, list, bytes).
TYPE_FLAG_WEAKREF      equ 0x0040
; The type owns its heap-allocated PyBufferProcs table (allocated by
; slot_ensure_table); freed in user_type_dealloc, never inherited.
TYPE_FLAG_OWNS_BUFFER  equ 0x0080
TYPE_FLAG_INT_SUBCLASS equ 0x0100
TYPE_FLAG_STR_SUBCLASS equ 0x0200
TYPE_FLAG_LIST_SUBCLASS equ 0x0400
TYPE_FLAG_TUPLE_SUBCLASS equ 0x0800
TYPE_FLAG_DICT_SUBCLASS equ 0x1000
TYPE_FLAG_SET_SUBCLASS equ 0x4000   ; 0x2000 is TYPE_FLAG_HAS_SLOTS
TYPE_FLAG_HAS_SLOTS     equ 0x2000
; Instances of this type are classes (set on `type` and all custom metaclasses,
; so class checks and classmethod binding handle user metaclasses uniformly).
TYPE_FLAG_METATYPE      equ 0x8000
; float and complex keep their value inline, exactly as int and str do, so a
; subclass cannot come from instance_new either -- it has to be built by the
; base's own constructor, and every conversion helper has to recognise it.
; The low nibble range is full; these two start the next one.
TYPE_FLAG_FLOAT_SUBCLASS   equ 0x10000
TYPE_FLAG_COMPLEX_SUBCLASS equ 0x20000
; bytearray keeps its bytes in a separate allocation, so a subclass instance
; owns memory the generic instance_dealloc knows nothing about.
TYPE_FLAG_BYTEARRAY_SUBCLASS equ 0x40000
; bytes keeps its data inline like str; this flag lets BINOP_REQUIRE_LEFT and
; bytes operations accept bytes subclasses whose ob_type != bytes_type.
TYPE_FLAG_BYTES_SUBCLASS equ 0x80000

; A type that cannot be subclassed (inverse of CPython's Py_TPFLAGS_BASETYPE):
; types are subclassable by default unless this flag is set.
TYPE_FLAG_FINAL          equ 0x100000

; Does anything in this type's MRO have an entry named __del__?  ANY entry:
; the bit stands in for "dunder_lookup finds something", not for "and it is
; callable", so `__del__ = None` still reaches dunder_call_1 and reports
; 'NoneType' object is not callable.  Maintained beside
; TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN and TYPE_FLAG_MRO_HAS_DATA_DESCR by
; type_refresh_attr_flags, so it is recomputed and pushed down every subclass
; whenever a class dict is written.
;
; Lets instance_dealloc skip the MRO/dict __del__ lookup for classes without a
; finalizer.  Every heaptype is initialized through type_from_parts, which runs
; the refresh so the bit stays current.
TYPE_FLAG_HAS_DEL        equ 0x200000

; The type's instances are AWAITABLE through tp_iter -- CPython's
; tp_as_async->am_await, which this tree has no slot for.  GET_AWAITABLE and
; GET_ANEXT accept tp_iter only when this flag is set, distinguishing internal
; awaitables from ordinary iterables.
TYPE_FLAG_AWAITABLE      equ 0x400000

; The class body declared __slots__ -- ANY __slots__, including one that names
; '__dict__' and so keeps the instance dict.
;
; TYPE_FLAG_HAS_SLOTS means "this class has no instance dict", which a
; __slots__ naming '__dict__' (or inheriting from a dict-bearing base) leaves
; clear.  weakref_referenceable checks TYPE_FLAG_DECLARED_SLOTS because
; declaring __slots__ suppresses weakref support unless '__weakref__' is also
; listed.
TYPE_FLAG_DECLARED_SLOTS equ 0x800000

; A STATIC type whose tp_dict defines __get__, so an instance of it found in a
; class dict is a descriptor and has to be bound on the way out.
;
; The attribute paths ask "is this a descriptor?" by looking __get__ up on the
; attribute's own type, gated on TYPE_FLAG_HEAPTYPE (builtin descriptors like
; property, getset, classmethod, staticmethod, function are special-cased by
; identity above it).  `super` (and any other static type defining __get__ in
; tp_dict) sets this flag so attribute lookup binds it without widening the
; gate to every static type.
TYPE_FLAG_DESCRIPTOR     equ 0x1000000

; TYPE_FLAG_MRO_HAS_DATA_DESCR narrowed to the HEAPTYPES of the MRO: some class
; written in Python, in this type's MRO, keeps something that may be a data
; descriptor in its dict.  The same over-approximation, from the same scan.
;
; Read on a METATYPE.  A data descriptor on a class's metaclass outranks the
; class's own dict, but `type`'s getsets -- in every metaclass's MRO, so the
; wide flag is set on all of them -- are answered by type_getattr_meta's
; ladder already.  What is left to look for is only ever in a metaclass the
; user wrote, and this bit says whether there is one, so a class made by
; ABCMeta or EnumType pays nothing for the check either.
TYPE_FLAG_HEAP_DATA_DESCR equ 0x2000000

; The type OWNS the method table that tp_as_number / tp_as_sequence /
; tp_as_mapping points at: slot_ensure_table allocated it for this type, as a
; fresh table or as its own copy of an ancestor's.  A pointer inherited as it
; stands -- a builtin base's static table, or a heap base's -- is not the
; type's to free, and the pointer alone cannot say which it is.
; user_type_dealloc frees only the tables flagged here.  Never inherited:
; type_from_parts copies only the family bits.
TYPE_FLAG_OWNS_NUMBER   equ 0x4000000
TYPE_FLAG_OWNS_SEQUENCE equ 0x8000000
TYPE_FLAG_OWNS_MAPPING  equ 0x10000000
TYPE_FLAG_OSERROR_SUBCLASS equ 0x20000000
; array.array keeps its scalar buffer out of line, so subclass instances own
; ob_data that instance_dealloc must free and array ops must recognise.
TYPE_FLAG_ARRAY_SUBCLASS   equ 0x40000000
; Eligible for slotted sharded refcounting (REF_TID_SHARDED) when shared across
; threads: functions, code objects, modules, classes, bound methods, descriptors.
TYPE_FLAG_SHARDED_RC       equ 0x80000000

; Type version lives in PyTypeObject.tp_version (32-bit dword at +240).
; Zero means unversioned (never cached); type_bump_version skips 0 on wrap.

; Comparison opcodes (used by tp_richcompare)
PY_LT equ 0
PY_LE equ 1
PY_EQ equ 2
PY_NE equ 3
PY_GT equ 4
PY_GE equ 5

;; ============================================================================
;; PyFrame
;; ============================================================================

; Execution frame layout
struc PyFrame
    .prev_frame:    resq 1  ; +0:  ptr to previous frame
    .code:          resq 1  ; +8:  ptr to code object
    .globals:       resq 1  ; +16: ptr to globals dict
    .builtins:      resq 1  ; +24: ptr to builtins dict
    .locals:        resq 1  ; +32: ptr to locals dict (or NULL for fast locals)
    .instr_ptr:     resq 1  ; +40: saved bytecode pointer
    .stack_ptr:     resq 1  ; +48: saved value stack pointer
    .stack_base:    resq 1  ; +56: ptr to bottom of the value stack
    ; How many PUSH_EXC_INFOs this frame has executed and not yet popped.
    ; Zero means the frame is handling nothing of its own and merely SHARES
    ; its caller's exception; anything else means it has one, and .exc_state
    ; below is where eval_return parks it.  Only a generator or coroutine can
    ; suspend with this non-zero, which is the whole reason it is on the frame
    ; and not in a register.
    .exc_depth:     resd 1  ; +64: unpopped PUSH_EXC_INFO count
    .nlocalsplus:   resd 1  ; +68: number of locals + cells + frees
    .func_obj:      resq 1  ; +72: ptr to function object (for closures)
    .disp_ip:       resq 1  ; +80: the bytecode IP of the instruction this
                            ;      frame last dispatched (before the advance),
                            ;      published by DISPATCH on every instruction.
                            ;      For the running frame it is where the
                            ;      unwinder resumes and what f_lineno reads; for
                            ;      an outer frame it is the call it is waiting
                            ;      in.  Zeroed at frame creation, so a frame that
                            ;      has never run reads 0.  instr_ptr cannot
                            ;      carry it: non-zero there means the frame is
                            ;      SUSPENDED, and func_call reads it to decide
                            ;      whether to free the frame.
    .exc_state:     resq 1  ; +88: the exception this frame is HANDLING while
                            ;      it is suspended, owned, or 0.  Only a
                            ;      generator or coroutine ever has one: an
                            ;      ordinary frame shares the caller's, which
                            ;      is what handled_exception already holds,
                            ;      and returns before anything else can run.
                            ;      gen_send swaps it with the global around
                            ;      each resume -- CPython's gi_exc_state.
    .frame_obj:     resq 1  ; +96: the PyFrameObject looking at this frame,
                            ;      BORROWED, or 0.  It is what makes
                            ;      sys._getframe() answer the same object
                            ;      twice and lets a trace function write
                            ;      f_trace back -- bdb compares frames by
                            ;      identity across events.  Three places must
                            ;      agree it is borrowed: frame_new zeroes it
                            ;      (the pool does not), frame_free detaches,
                            ;      and frameobj_dealloc clears it.
    .gen_owner:     resq 1  ; +104: the generator or coroutine whose frame this
                            ;      is, BORROWED, or 0 for an ordinary call.
                            ;      frame.clear() needs it: closing a suspended
                            ;      generator from the outside means reaching
                            ;      the generator, and a frame object only has
                            ;      the frame.  Borrowed because the generator
                            ;      owns the frame, not the other way round.
    ; How this frame was entered, and therefore how it is left.  Zero is a
    ; C-level `call eval_frame` -- a module body, an eval(), a class body, a
    ; generator resume, func_call's slow path -- and eval_return leaves such a
    ; frame with a `ret`.  Anything else means a bytecode handler pushed the
    ; frame INLINE and there is no `ret` to go back to: eval_return restores
    ; the caller and jumps to that handler's resume instead.  .entry_slots is
    ; the resume's one piece of state, the value-stack slots the call
    ; consumed, and it has to be read out of the frame before it is freed.
    .entry_kind:    resd 1  ; +112: FRAME_ENTRY_*
    .entry_slots:   resd 1  ; +116: inline only
    .disp_sp:       resq 1  ; +120: the value stack top DISPATCH published
                            ;      with .disp_ip -- what the unwinder restores
                            ;      r13 from.  Written before it is read: the
                            ;      frame's first eval_frame entry stores it.
    .mon_last_line: resd 1  ; +128: PEP 669 last reported LINE (-1 = none/after RESUME)
    .mon_last_off:  resd 1  ; +132: PEP 669 last byte offset (-1 = none)
    .ns_flags:      resd 1  ; +136: FRAME_NS_* cached namespace exact-dict flags
    .ns_pad:        resd 1  ; +140: alignment padding
    .localsplus:            ; +144: Value array (variable size)
endstruc

FRAME_NS_EXACT_DICTS equ 1  ; globals and builtins are both exact PyDictObject

FRAME_ENTRY_CALL   equ 0    ; entered by `call eval_frame`; left by `ret`
FRAME_ENTRY_INLINE equ 1    ; pushed by CALL_PY_EXACT; left by eval_inline_resume

; The frame pool: four size classes, each a singly-linked freelist whose next
; link lives in the block's first word, capped so a burst of deep recursion
; does not park megabytes there for ever.  A pool record is (head, count),
; selected as a unit with `lea rcx, [rel frame_pool_free_N]` and then indexed.
;
; They are here rather than in src/frame.asm because the specialized call
; pops the smallest class inline -- that is the size of nearly every frame,
; and going through frame_pool_get for it is a call, a size ladder and a
; return.  Everything else, including every push back, is still frame.asm's.
FRAME_POOL_CLASS_0  equ 256
FRAME_POOL_CLASS_1  equ 512
FRAME_POOL_CLASS_2  equ 1024
FRAME_POOL_CLASS_3  equ 2048
FRAME_POOL_MAX_FREE equ 16
FRAME_POOL_HEAD     equ 0
FRAME_POOL_COUNT    equ 8

FRAME_HEADER_SIZE equ PyFrame.localsplus

; The snapshot sys._getframe() hands back.  A PyFrame is pooled and recycled,
; so an object holding one would be looking at a later call's frame; this
; copies what a caller can read and outlives the frames.
struc PyFrameObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .f_back:      resq 1  ; +24: the next snapshot outward, owned, or 0
    .f_code:      resq 1  ; +32
    .f_globals:   resq 1  ; +40
    .f_locals:    resq 1  ; +48
    .f_builtins:  resq 1  ; +56
    .f_lineno:    resq 1  ; +64: where the frame was when the snapshot ran,
                          ;      or, for a live one, recomputed on every read
    .f_lasti:     resq 1  ; +72: a BYTE offset into co_code, as CPython's is
    .f_frame:     resq 1  ; +80: the live PyFrame this is a view onto,
                          ;      BORROWED, or 0 once it has been detached.
                          ;      Zero from the start for a snapshot -- a
                          ;      traceback entry's frame is long gone.
    .f_trace:     resq 1  ; +88: the local trace function, owned, or 0
    .f_trace_lines:   resq 1  ; +96: 1 by default, as CPython's is
    .f_trace_opcodes: resq 1  ; +104: 0 by default
    .ft_line:     resq 1  ; +112: the line last reported to the tracer, or -1.
                          ;       A 'line' event fires when the line CHANGES,
                          ;       or on any backward jump; these two words are
                          ;       what "changes" is measured against, and both
                          ;       reset at frame entry and at generator resume
    .ft_prev:     resq 1  ; +120: the offset last executed, in code units
    .f_fast:      resq 1  ; +128: detached localsplus Value[] array, or 0
    .f_nfast:     resq 1  ; +136: entry count of f_fast
endstruc

;; ============================================================================
;; Exceptions, tracebacks, and the fatal error codes
;; ============================================================================

; Exception type IDs
EXC_BASE_EXCEPTION     equ 0
EXC_EXCEPTION          equ 1
EXC_TYPE_ERROR         equ 2
EXC_VALUE_ERROR        equ 3
EXC_KEY_ERROR          equ 4
EXC_INDEX_ERROR        equ 5
EXC_ATTRIBUTE_ERROR    equ 6
EXC_NAME_ERROR         equ 7
EXC_RUNTIME_ERROR      equ 8
EXC_STOP_ITERATION     equ 9
EXC_ZERO_DIVISION      equ 10
EXC_IMPORT_ERROR       equ 11
EXC_NOT_IMPLEMENTED    equ 12
EXC_FILE_NOT_FOUND     equ 13
EXC_OVERFLOW_ERROR     equ 14
EXC_ASSERTION_ERROR    equ 15
EXC_KEYBOARD_INTERRUPT equ 16
EXC_MEMORY_ERROR       equ 17
EXC_RECURSION_ERROR    equ 18
EXC_SYSTEM_EXIT        equ 19
EXC_OS_ERROR           equ 20
EXC_LOOKUP_ERROR       equ 21
EXC_ARITHMETIC_ERROR   equ 22
EXC_UNICODE_ERROR          equ 23
EXC_BASE_EXCEPTION_GROUP   equ 24
EXC_EXCEPTION_GROUP        equ 25
EXC_CANCELLED_ERROR        equ 26
EXC_STOP_ASYNC_ITERATION   equ 27
EXC_TIMEOUT_ERROR          equ 28

; Exception object
struc PyExceptionObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .exc_type:      resq 1  ; +24: ptr to exception type object
    .exc_value:     resq 1  ; +32: value, as a Value
    .exc_tb:        resq 1  ; +40: ptr to traceback or NULL
    .exc_context:   resq 1  ; +48: ptr to __context__ or NULL
    .exc_cause:     resq 1  ; +56: ptr to __cause__ or NULL
    .exc_args:      resq 1  ; +64: ptr to args tuple or NULL
    .exc_dict:      resq 1  ; +72: ptr to instance dict or NULL (for custom attrs)
    .exc_suppress:  resq 1  ; +80: __suppress_context__ (set by `raise .. from`)
endstruc

; OSError's native fields follow the BaseException header.
struc PyOSErrorObject
    .base:      resb PyExceptionObject_size
    .errno:     resq 1
    .strerror:  resq 1
    .filename:  resq 1
    .filename2: resq 1
    .written:   resq 1  ; normalized integer Value, or NULL when unset
endstruc

; Exception group object (extends PyExceptionObject with eg_exceptions)
struc PyExceptionGroupObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .exc_type:      resq 1  ; +24
    .exc_value:     resq 1  ; +32 (message, as a Value)
    .exc_tb:        resq 1  ; +40
    .exc_context:   resq 1  ; +48
    .exc_cause:     resq 1  ; +56
    .exc_args:      resq 1  ; +64
    .exc_dict:      resq 1  ; +72: ptr to instance dict or NULL
    .exc_suppress:  resq 1  ; +80: __suppress_context__
    .eg_exceptions: resq 1  ; +88: tuple of sub-exceptions
endstruc

; Identical traceback entries printed before "[Previous line repeated N more
; times]" -- TB_RECURSIVE_CUTOFF in CPython's traceback.c and traceback.py.
TB_RECURSIVE_CUTOFF equ 3

; Traceback object
struc PyTracebackObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .tb_next:   resq 1  ; +24: ptr to next traceback or NULL
    .tb_lineno: resq 1  ; +32: line number (i64), 0 when unknown
    .tb_code:   resq 1  ; +40: owned ref to the PyCodeObject, or NULL
    .tb_lasti:  resq 1  ; +48: instruction byte offset into co_code (-1 if before start)
    .tb_frame:  resq 1  ; +56: owned ref to PyFrameObject, or NULL
endstruc

; Fatal error codes (non-Python, internal)

;; ============================================================================
;; Builtin function ids and PyBuiltinObject
;; ============================================================================

; Builtin function identifiers

; Builtin C function object
struc PyBuiltinObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .func_flags:  resq 1  ; +24: BF_* flags (BF_KWARGS = accepts keyword args)
    .func_name:   resq 1  ; +32: ptr to name string
    .func_ptr:    resq 1  ; +40: ptr to C implementation
    .min_args:    resq 1  ; +48: minimum nargs (including self), 0 = no check
    .max_args:    resq 1  ; +56: >=0 max, -1 unlimited, <=-2 max=(-v)-2 (sets BF_KWARGS)
    ; The two below are what a repr needs and nothing else reads.  CPython
    ; has three distinct types here -- builtin_function_or_method,
    ; method_descriptor and wrapper_descriptor -- reprd three ways; this tree
    ; has one, so the type it belongs to and which kind it is are fields.
    .func_owner:  resq 1  ; +64: the type whose method this is, or 0
    .func_kind:   resq 1  ; +72: 0 plain function, 1 method, 2 slot wrapper, 3 on-type, 4 pywrap
    .func_module: resq 1  ; +80: module name str (owned) for non-builtins, or 0
    .func_self:   resq 1  ; +88: bound receiver Value (or wrapped PyFuncObject* for PYWRAP), or 0
endstruc

BF_KWARGS             equ 1

BUILTIN_KIND_FUNCTION equ 0
BUILTIN_KIND_METHOD   equ 1
BUILTIN_KIND_WRAPPER  equ 2
; Wrapped in a classmethod or a staticmethod, so it belongs to the TYPE
; rather than to an instance: int.from_bytes, float.fromhex, dict.fromkeys,
; str.maketrans.  CPython's METH_CLASS and METH_STATIC both repr this way --
; "<built-in method from_bytes of type object at 0x...>" -- and the receiver
; check in builtin_func_call has to leave them alone, since what arrives is a
; class or nothing at all rather than one of the owner's instances.
BUILTIN_KIND_ON_TYPE equ 3
; Python stand-in function wrapped as a non-binding builtin_function_or_method
; (used by lib/*.py modules like _io.open so storing on a class never binds).
BUILTIN_KIND_PYWRAP  equ 4

;; ============================================================================
;; The GC header, and the traverse helpers
;; ============================================================================

; Cycle-collecting GC, CPython 3.12 compatible

; PyGC_Head — prepended BEFORE PyObject in GC-tracked allocations
; User code gets pointer at alloc_ptr + GC_HEAD_SIZE
struc PyGC_Head
    .gc_next: resq 1       ; +0: doubly-linked list next (ptr to PyGC_Head)
    .gc_prev: resq 1       ; +8: prev ptr; low 2 bits = state flags during collection
endstruc

GC_HEAD_SIZE equ PyGC_Head_size   ; 16

; gc.set_debug() flags, with CPython's values.  DEBUG_LEAK is the union of
; the three that keep something around to look at.
GC_DEBUG_STATS         equ 1
GC_DEBUG_COLLECTABLE   equ 2
GC_DEBUG_UNCOLLECTABLE equ 4
GC_DEBUG_SAVEALL       equ 32
GC_DEBUG_LEAK          equ GC_DEBUG_COLLECTABLE | GC_DEBUG_UNCOLLECTABLE | GC_DEBUG_SAVEALL

; GC state bits stored in low 2 bits of gc_prev
GC_PREV_MASK_COLLECTING equ 1     ; object is in unreachable set
GC_PREV_MASK_FINALIZED  equ 2     ; __del__ has already run on this object
GC_PREV_SHIFT           equ 2     ; gc_refs stored in bits 2+
GC_PREV_MASK            equ ~3    ; mask to extract prev pointer (clear low 2 bits)

; VISIT_V — call visit callback on a NaN-boxed Value if it holds a pointer
; r14 must be loaded with the visit callback function pointer before use
%macro VISIT_V 2                  ; %1 = Value reg, %2 = scratch (clobbered)
    lea %2, [%1 - 1]
    cmp %2, [rel v_ptr_max_m1]
    ja %%skip                     ; immediate or NULL — not a reference
%ifnidni %1, rdi
    mov rdi, %1
%endif
    call r14                      ; visit callback(obj)
%%skip:
%endmacro

; VISIT_PTR — call visit callback on a plain heap pointer (NULL-safe)
%macro VISIT_PTR 1                ; %1 = ptr_reg
    test %1, %1
    jz %%skip
%ifnidni %1, rdi
    mov rdi, %1
%endif
    call r14
%%skip:
%endmacro

%endif ; OBJECT_INC
