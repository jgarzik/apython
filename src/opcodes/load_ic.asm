; opcodes/load_ic.asm - the inline-cache opcodes for loads
;
; The four specialized load handlers, each of which rewrites itself into the
; bytecode once the generic handler has seen what the site actually does, and
; each of which guards the shape it was specialized for:
;
;   112  LOAD_GLOBAL_MODULE           name found in the module globals
;   111  LOAD_GLOBAL_BUILTIN          name found in builtins
;    82  LOAD_ATTR_METHOD_WITH_VALUES a method reached through the type dict
;    73  LOAD_ATTR_INSTANCE_VALUE     a plain attribute reached through the instance
;   240  STORE_ATTR_INSTANCE    a plain attribute written through the instance
;   242  LOAD_ATTR_PROPERTY     a @property, whose getter runs without a call
;
; Companion to load.asm (which owns the generic handlers, the attribute
; protocol, and error messages).  Nothing here calls into load.asm's file-local
; helpers: each deopt writes the generic opcode byte back and jumps to the
; generic handler with ecx still holding the full oparg.
;
; That last point is not a detail.  LOAD_ATTR and LOAD_GLOBAL take a name
; index wide enough to carry an EXTENDED_ARG prefix, and op_extended_arg
; composes the full argument into ecx and jumps without leaving it anywhere in
; the byte stream.  Rewinding rbx by two to re-dispatch would land past the
; prefix and read the low byte as the whole argument; these deopt by jumping
; instead, and nothing between a handler's entry and its deopt label may touch
; rcx.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern opcode_dispatch_table
extern obj_dealloc
extern obj_decref
extern op_load_attr
extern op_load_global
extern op_store_attr

extern func_type
extern frame_new
extern frame_alloc_inline
extern frame_free
extern eval_frame
extern eval_exception_unwind
extern builtins_dict_global

section .text

;; ============================================================================
;; op_load_global_module (112) -> nothing; pushes the global and dispatches
;;
;; The specialized LOAD_GLOBAL for a name that was found in the module's own
;; globals.  Reads the entry by its cached dense index, which costs neither
;; the hash nor the probe, and verifies it IS that name's entry: the index is
;; inside the table, and the key there is the very name object.  A dict has a
;; key once, so that is the whole proof and no version is needed.
;;
;; Self-validating index and key-identity checks (rather than a per-dict write
;; counter) ensure a code object run against different namespaces (e.g. exec()
;; or types.FunctionType) never reads out of bounds or from the wrong dict.
;;
;; The guards run BEFORE anything touches the value stack, so a deopt has
;; nothing to undo.
;;
;; CACHE layout at rbx: [+0]=state(1=MODULE) [+2]=index
;; ============================================================================
DEF_FUNC_BARE op_load_global_module
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .lgm_deopt_mt
%else
    jne .lgm_mt
%endif
    mov rdi, [r12 + PyFrame.globals]
    extern dict_type
    lea rsi, [rel dict_type]
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgm_deopt
    movzx eax, word [rbx + 2]  ; CACHE[1] = index
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae .lgm_deopt
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax               ; rdi = entry ptr
    mov edx, ecx
    shr edx, 1                 ; the name index
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx*8]
    cmp [rdi + DictEntry.key], rsi
    jne .lgm_deopt
    ; A deleted entry has a NULL key, so the compare above refused it.
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz .lgm_deopt

    ; Guards passed — now push NULL if needed
    test ecx, 1
    jz .lgm_no_null
    VPUSH_NULL
.lgm_no_null:
    mov r14, rax
    INCREF_V_VM r14, rdx
    add rbx, 8
    DISPATCH_S1

%ifndef NO_THREADED_IC
.lgm_mt:
    IC_READ_LOCK_VM
    mov rdi, [r12 + PyFrame.globals]
    lea rsi, [rel dict_type]
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgm_mt_deopt
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .lgm_mt_deopt
%ifdef HELGRIND
    HG_HAPPENS_AFTER rdi
    lea rax, [rdi + PyDictObject.dk_nentries]
    HG_DISABLE_CHECKING rax, 16
%endif
    movzx eax, word [rbx + 2]
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae .lgm_mt_deopt
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax
    mov edx, ecx
    shr edx, 1
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx*8]
    cmp [rdi + DictEntry.key], rsi
    jne .lgm_mt_deopt
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz .lgm_mt_deopt
    INCREF_V_VM rax, rdx
    IC_READ_UNLOCK_VM
    test ecx, 1
    jz .lgm_mt_no_null
    VPUSH_NULL
.lgm_mt_no_null:
    mov r14, rax
    add rbx, 8
    DISPATCH_S1
.lgm_mt_deopt:
    IC_READ_UNLOCK_VM
    jmp .lgm_deopt_mt
%endif

.lgm_deopt:
    mov word [rbx], 0          ; ST: allow fresh re-specialization
.lgm_deopt_mt:
    ; Deopt into the generic handler with the argument ecx already
    ; holds.  Rewinding rbx by two and re-dispatching would drop a
    ; preceding EXTENDED_ARG, and both of these carry one as soon as
    ; a module has enough names: the arg is (name index << 1 | flag).
    mov byte [rbx - 2], 116
    jmp op_load_global
END_FUNC op_load_global_module

;; ============================================================================
;; op_load_global_builtin (111) -> nothing; pushes the builtin and dispatches
;;
;; The specialized LOAD_GLOBAL for a name that was not in the module globals
;; and was found in builtins.  The builtins entry is verified the way the
;; module one is, by bounds and key.  The globals dict has to be shown NOT to
;; have gained the name, which only a version can say: low 32 bits (seq) +
;; high tid bits (>> 40 | 0x8000) of dk_version, preventing cross-thread
;; low-32-bit sequence collisions.
;;
;; CACHE layout at rbx: [+0]=(tid|0x8000) [+2]=index [+4]=globals version lo32
;; ============================================================================
DEF_FUNC_BARE op_load_global_builtin
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .lgb_deopt_mt
%else
    jne .lgb_mt
%endif
    ; Guard 1: nothing has been written to the globals dict
    mov rdi, [r12 + PyFrame.globals]
    lea rsi, [rel dict_type]
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgb_deopt
    mov rax, [rdi + PyDictObject.dk_version]
    cmp eax, dword [rbx + 4]
    jne .lgb_deopt
    shr rax, 40
    or ax, 0x8000
    cmp ax, word [rbx]
    jne .lgb_deopt

    ; Guard 2: the builtins entry at the cached index is this name's
    mov rdi, [r12 + PyFrame.builtins]
    V_TEST_PTR rdi, rax
    ja .lgb_deopt
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgb_deopt
    movzx eax, word [rbx + 2]  ; CACHE[1] = index
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae .lgb_deopt
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax               ; rdi = entry ptr
    mov edx, ecx
    shr edx, 1                 ; the name index
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx*8]
    cmp [rdi + DictEntry.key], rsi
    jne .lgb_deopt
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz .lgb_deopt

    ; Guards passed — now push NULL if needed
    test ecx, 1
    jz .lgb_no_null
    VPUSH_NULL
.lgb_no_null:
    mov r14, rax
    INCREF_V_VM r14, rdx
    add rbx, 8
    DISPATCH_S1

%ifndef NO_THREADED_IC
.lgb_mt:
    ; Guard 1 + Guard 2 inside asymmetric-RCU section so CACHE[+0..+7] and
    ; builtins->entries cannot tear or be freed during concurrent updates.
    IC_READ_LOCK_VM
    mov rdi, [r12 + PyFrame.globals]
    lea rsi, [rel dict_type]
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgb_mt_deopt
    mov rax, [rdi + PyDictObject.dk_version]
    cmp eax, dword [rbx + 4]
    jne .lgb_mt_deopt
    shr rax, 40
    or ax, 0x8000
    cmp ax, word [rbx]
    jne .lgb_mt_deopt

    mov rdi, [r12 + PyFrame.builtins]
    V_TEST_PTR rdi, rax
    ja .lgb_mt_deopt
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgb_mt_deopt
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .lgb_mt_deopt
%ifdef HELGRIND
    HG_HAPPENS_AFTER rdi
    lea rax, [rdi + PyDictObject.dk_nentries]
    HG_DISABLE_CHECKING rax, 16
%endif
    movzx eax, word [rbx + 2]
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae .lgb_mt_deopt
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax
    mov edx, ecx
    shr edx, 1
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx*8]
    cmp [rdi + DictEntry.key], rsi
    jne .lgb_mt_deopt
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz .lgb_mt_deopt
    INCREF_V_VM rax, rdx
    IC_READ_UNLOCK_VM
    test ecx, 1
    jz .lgb_mt_no_null
    VPUSH_NULL
.lgb_mt_no_null:
    mov r14, rax
    add rbx, 8
    DISPATCH_S1
.lgb_mt_deopt:
    IC_READ_UNLOCK_VM
    jmp .lgb_deopt_mt
%endif

.lgb_deopt:
    mov word [rbx], 0          ; ST: allow fresh re-specialization
.lgb_deopt_mt:
    ; See .lgm_deopt.
    mov byte [rbx - 2], 116
    jmp op_load_global
END_FUNC op_load_global_builtin

;; ============================================================================
;; op_load_attr_method_no_dict (81) -> nothing; pushes [method, self] and dispatches
;;
;; Specialized LOAD_ATTR for dictless immutable static builtin instances
;; (dict, list, str, set, frozenset, tuple, bytes, bytearray, ...).
;; Because the static type's tp_dict never mutates after startup and
;; tp_dictoffset == 0 (no instance dict can shadow the method), a single
;; tp_version guard is complete and sufficient.
;;
;; CACHE layout at rbx: [+0]=type version(32b), [+6]=descr(64b)
;; ============================================================================
DEF_FUNC_BARE op_load_attr_method_no_dict
    VPEEK rdi                       ; obj (stays as self)
    V_TEST_PTR rdi, rax
    ja .lamnd_deopt
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, [rbx]                  ; CACHE[+0] = static type version
    jne .lamnd_deopt

    mov rax, [rbx + 6]              ; cached descriptor (PyBuiltinObject*)
    INCREF_OBJ_VM rax, rdx
    mov [r13 - 8], rax              ; overwrite obj slot with method
    VPUSH_PTR rdi                   ; push obj on top as self
    add rbx, 18                     ; skip 9 CACHE entries
    DISPATCH

.lamnd_deopt:
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .lamnd_deopt_mt
    mov dword [rbx], 0              ; ST: allow fresh re-specialization
.lamnd_deopt_mt:
    mov byte [rbx - 2], OP_LOAD_ATTR
    jmp op_load_attr
END_FUNC op_load_attr_method_no_dict

;; ============================================================================
;; op_load_attr_method_with_values (82) - Specialized LOAD_ATTR for method-style loads
;;
;; Fast path for flag=1 method loads from type dict (no tp_getattr path).
;; Guards: the type's VERSION matches, tp_dict dk_version matches, and the
;; instance dict cannot shadow the name.
;; CACHE layout at rbx: [+0]=type version(32b), [+4]=dk_version(16b),
;;                      [+6]=descr(64b)
;;
;; Guard on the monotonic global type version rather than the type pointer:
;; versions are never reused, so a freed class replaced by a new one at the
;; same heap address cannot match a stale cached descriptor.
;;
;; Stack effect: ..., obj -> ..., obj(self), method
;; (obj stays as self, cached method pushed on top)
;; ============================================================================
DEF_FUNC_BARE op_load_attr_method_with_values
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .lam_deopt_mt
%else
    jne .lam_mt
%endif
    ; ecx = arg (name_index << 1 | flag=1)
    ; VPEEK obj (don't pop -- stays as self if guards pass, or for deopt)
    VPEEK rdi

    ; The inline cache only applies to real objects
    V_TEST_PTR rdi, rax
    ja .lam_deopt

    ; Guard 1: the type's VERSION == the cached one
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, [rbx]                 ; CACHE[+0]
    jne .lam_deopt

    ; Guard 2: type->tp_dict->dk_version == cached dk_version
    mov rax, [rax + PyTypeObject.tp_dict]
    mov rax, [rax + PyDictObject.dk_version]
    cmp ax, word [rbx + 4]         ; CACHE[+4]
    jne .lam_deopt

    ; Guard 3: the INSTANCE dict cannot shadow the name.
    ;
    ; Neither guard above says anything about it -- one pins the class, the
    ; other the class's dict -- so a warm site went on calling the class's
    ; method after `c.m = something` put one on the instance.  That was a
    ; wrong ANSWER, not a slow one, and it needed the same call site to run
    ; before and after the shadow to see: a fresh site is cold and takes the
    ; generic path, which is why the obvious test missed it.
    ;
    ; Fast path proof: no instance dict, or an empty one (covering every
    ; instance whose lazy dict has not been populated).  Instances that hold
    ; attributes probe below and deopt to the generic path if shadowing is
    ; possible.
    ;
    ; A dict that exists and holds something is PROBED rather than refused:
    ; the question is whether THIS name is in it, and dict_lookup answers
    ; "no" the moment it reaches an empty slot.  Reaching one here is the
    ; same proof, so the guard concludes absence only from that -- an
    ; occupied slot, a tombstone or a long chain all deopt and let the
    ; generic handler decide.
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_dictoffset]
    test rax, rax
    jz .lam_no_shadow             ; no instance dict at all
    cmp rax, TP_DICT_AT_TAIL
    je .lam_deopt                 ; str and bytes subclasses keep it elsewhere
    mov rax, [rdi + rax]
    test rax, rax
    jz .lam_no_shadow             ; lazy, and never created
    cmp qword [rax + PyDictObject.ob_size], 0
    je .lam_no_shadow             ; empty: nothing to shadow with

    ; The name, whose hash is cached: LOAD_ATTR's names are interned.
    ;
    ; `mov esi, ecx`, not `mov rsi, rcx`: the oparg is a DWORD in ecx and the
    ; high half of rcx is whatever was there.  Taking all sixty-four bits made
    ; the name index enormous, which read a "name" from past the end of
    ; co_names, hashed it, and probed an unrelated slot -- and that slot was
    ; empty, so the guard reported absence for a name that was present.  The
    ; 32-bit move zero-extends, which is the whole fix.
    LOAD_CO_NAMES rdx
    mov esi, ecx
    shr esi, 1                    ; the arg is (name index << 1 | flag)
    mov rdx, [rdx + rsi*8]        ; the name str
    mov r8, [rdx + PyStrObject.ob_hash]
    cmp r8, -1
    je .lam_deopt                 ; unhashed: not worth computing here
    mov r11, [rax + PyDictObject.dk_indices]
    test r11, r11
    jz .lam_deopt                 ; the tables are allocated lazily
    mov r9, [rax + PyDictObject.capacity]
    test r9, r9
    jz .lam_deopt
    dec r9                        ; the mask
    mov rdx, r8                   ; perturb, separate from the original hash
    mov r10, r8
    and r10, r9                   ; the first slot dict_lookup would try
    mov r14d, 4                   ; at most four steps, then give up (r14 = free scratch)
.lam_probe:
    mov rsi, [r11 + r10*8]
    cmp rsi, DICT_IX_EMPTY
    je .lam_no_shadow             ; where dict_lookup stops and reports a miss
    cmp rsi, DICT_IX_DUMMY
    je .lam_probe_next            ; a tombstone: dict_lookup walks past it too

    ; An occupied slot has to be RULED OUT before walking past it.  Comparing
    ; the stored hash is what dict_lookup does first, and it is enough here:
    ; equal means it might be this name, so deopt and let the generic handler
    ; answer.  Skipping this test was the whole bug -- the probe walked past
    ; the slot the name was actually in and reported absence from the empty
    ; one after it.
    imul rsi, rsi, DICT_ENTRY_SIZE
    add rsi, [rax + PyDictObject.entries]
    cmp r8, [rsi + DictEntry.hash]
    je .lam_deopt

.lam_probe_next:
    dec r14d
    jz .lam_deopt
    DICT_PROBE_NEXT r10, rdx, r9
    jmp .lam_probe
.lam_no_shadow:

    ; Guards passed! CPython order: method (deeper), obj/self (TOS)
    ; obj is currently at [r13-8]; overwrite it with method, push obj on top
    mov rax, [rbx + 6]            ; cached descriptor (method ptr)
    INCREF_OBJ_VM rax, rdx
    mov rcx, [r13 - 8]            ; save obj (payload of TOS)
    mov [r13 - 8], rax            ; overwrite obj position with method
    VPUSH_PTR rcx                  ; push obj on top as self

    ; Skip 9 CACHE entries = 18 bytes
    add rbx, 18
    DISPATCH

%ifndef NO_THREADED_IC
.lam_mt:
    VPEEK rdi
    V_TEST_PTR rdi, rax
    ja .lam_deopt_mt

    ; Step 1: check instance dict cannot shadow name under OBJ_LOCK inst (+ plain dict).
    OBJ_LOCK rdi
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_dictoffset]
    test rax, rax
    jz .lam_mt_unlock_inst
    cmp rax, TP_DICT_AT_TAIL
    je .lam_mt_unlock_inst_deopt
    mov rax, [rdi + rax]
    test rax, rax
    jz .lam_mt_unlock_inst
    extern dict_type
    lea rdx, [rel dict_type]
    cmp [rax + PyObject.ob_type], rdx
    jne .lam_mt_unlock_inst_deopt
    OBJ_LOCK rax
    cmp qword [rax + PyDictObject.ob_size], 0
    je .lam_mt_unlock_both

    LOAD_CO_NAMES rdx
    mov esi, ecx
    shr esi, 1
    mov rdx, [rdx + rsi*8]
    mov r8, [rdx + PyStrObject.ob_hash]
    cmp r8, -1
    je .lam_mt_unlock_both_deopt
    mov r11, [rax + PyDictObject.dk_indices]
    test r11, r11
    jz .lam_mt_unlock_both_deopt
    mov r9, [rax + PyDictObject.capacity]
    test r9, r9
    jz .lam_mt_unlock_both_deopt
    dec r9
    mov rdx, r8
    mov r10, r8
    and r10, r9
    mov r14d, 4
.lam_mt_probe:
    mov rsi, [r11 + r10*8]
    cmp rsi, DICT_IX_EMPTY
    je .lam_mt_unlock_both
    cmp rsi, DICT_IX_DUMMY
    je .lam_mt_probe_next
    imul rsi, rsi, DICT_ENTRY_SIZE
    add rsi, [rax + PyDictObject.entries]
    cmp r8, [rsi + DictEntry.hash]
    je .lam_mt_unlock_both_deopt
.lam_mt_probe_next:
    dec r14d
    jz .lam_mt_unlock_both_deopt
    DICT_PROBE_NEXT r10, rdx, r9
    jmp .lam_mt_probe

.lam_mt_unlock_both:
    OBJ_UNLOCK rax
.lam_mt_unlock_inst:
    OBJ_UNLOCK rdi

    ; Step 2: asymmetric-RCU guard + INCREF cached method (zero OBJ_LOCK held).
    IC_READ_LOCK_VM
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, [rbx]
    jne .lam_mt_rcu_deopt
    mov rax, [rax + PyTypeObject.tp_dict]
    mov rax, [rax + PyDictObject.dk_version]
    cmp ax, word [rbx + 4]
    jne .lam_mt_rcu_deopt
    mov rax, [rbx + 6]
    INCREF_OBJ_VM rax, rdx
    IC_READ_UNLOCK_VM

    mov rcx, [r13 - 8]
    mov [r13 - 8], rax
    VPUSH_PTR rcx
    add rbx, 18
    DISPATCH

.lam_mt_rcu_deopt:
    IC_READ_UNLOCK_VM
    jmp .lam_deopt_mt
.lam_mt_unlock_both_deopt:
    OBJ_UNLOCK rax
.lam_mt_unlock_inst_deopt:
    OBJ_UNLOCK rdi
    jmp .lam_deopt_mt
%endif

.lam_deopt:
    mov dword [rbx], 0
.lam_deopt_mt:
    ; Deopt into the generic handler with the argument ecx already
    ; holds.  Rewinding rbx by two and re-dispatching would drop a
    ; preceding EXTENDED_ARG, and both of these carry one as soon as
    ; a module has enough names: the arg is (name index << 1 | flag).
    mov byte [rbx - 2], 106
    jmp op_load_attr
END_FUNC op_load_attr_method_with_values

;; ============================================================================
;; op_load_attr_instance_value (73) -> nothing; replaces TOS with the attribute
;;
;; The data-load counterpart of LOAD_ATTR_METHOD.  A plain `self.x` had no
;; inline cache at all: LOAD_ATTR's only one was for methods, so an ordinary
;; attribute read went through op_load_attr's whole prologue, tp_getattr,
;; instance_getattr, instance_getattr_default, LOAD_INST_DICT and dict_get --
;; hashing the name and probing the table every time.  `c.m()` measured 0.40x
;; of CPython against 1.00x for a plain `f()`, and a profile put the
;; difference here rather than anywhere in the call machinery.
;;
;; CACHE, 18 bytes, the same budget the method cache spends:
;;     [+0]   the type's version, 4 bytes
;;     [+4]   the dense index into the instance dict's entry array, 2 bytes
;;     [+6]   spare
;;
;; The NAME is not cached.  It is taken from co_names at hit time, which costs
;; one load and leaves room for the version.
;;
;; CPython caches (type version, keys version, index) and can trust the index
;; because its instances share their keys object.  Ours do not: two instances
;; of one class can have completely different dict layouts, from an __init__
;; with a branch in it.  So the index is not trusted -- the KEY at that index
;; is compared against the name, which makes the read self-validating and
;; needs no INSTANCE dict version at all.  A hit is then exactly what dict_get
;; would have returned, without the hash or the probe.
;;
;; That comparison is by POINTER, which relies on string interning
;; (src/pyo/strintern.asm): dict_set keeps the first writer's key object, so
;; interning ensures `self.x` written in one method matches `self.x` read in
;; another by pointer identity.
;;
;; One type-version compare pins both the type (versions come from a monotonic
;; global counter, immune to heap address reuse) and every MRO invariant checked
;; at install time, since mutations flow through type_refresh_attr_flags and
;; stamp a new version down all subclasses.
;; ============================================================================
DEF_FUNC_BARE op_load_attr_instance_value
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .lai_deopt_mt
%else
    jne .lai_mt
%endif
    ; ecx is the oparg and MUST survive to .lai_deopt, which hands it to
    ; op_load_attr -- so nothing below touches rcx.  Getting that wrong is not
    ; a wrong answer, it is op_load_attr reading co_names out of bounds with a
    ; name index of (garbage >> 1), and the wild pointer surfaces later inside
    ; dict_get.
    VPEEK rdi                      ; the object; not popped until it is a hit
    V_TEST_PTR rdi, rax
    ja .lai_deopt

    ; Guard 1: the class, in the state the install site vetted it in.
    ;
    ; One type-version compare pins both the type (monotonic counter, immune to
    ; address reuse) and the install-time MRO checks (no custom __getattribute__,
    ; no data descriptor for this name), all invalidated via
    ; type_refresh_attr_flags down every subclass.
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]           ; CACHE[+0] = the type's version
    jne .lai_deopt

    ; Guard 2: there is an instance dict, and the cached slot is inside the
    ; part of its dense array that has ever been used.
    LOAD_INST_DICT rsi, rdi, .lai_deopt
    test rsi, rsi
    jz .lai_deopt
    movzx r8d, word [rbx + 4]      ; CACHE[+4] = dense index
    cmp r8, [rsi + PyDictObject.dk_nentries]
    jae .lai_deopt

    ; Guard 3: that slot still holds THIS name.  The index alone proves
    ; nothing -- two instances of one class can have completely different dict
    ; layouts, from an __init__ with a branch in it -- so the KEY is compared,
    ; which makes the read self-validating and needs no instance dict version.
    ; The name comes from co_names rather than the cache: it is the site's own
    ; name, so it is always right, and a cached borrowed pointer to it would
    ; be one more thing to keep alive.
    ;
    ; That comparison is by POINTER, relying on string interning
    ; (src/pyo/strintern.asm) so `self.x` shares one key object across methods.
    mov rdx, [rsi + PyDictObject.entries]
    imul r8, r8, DICT_ENTRY_SIZE
    add rdx, r8
    mov r9d, ecx                   ; the oparg, untouched
    shr r9d, 1                     ; arg >> 1 = the co_names index
    shl r9d, 3
    LOAD_CO_NAMES r10
    mov r9, [r10 + r9]
    cmp r9, [rdx + DictEntry.key]
    jne .lai_deopt

    ; Guard 4: it is not a hole.  A deleted entry keeps its position with a
    ; NULL key, which guard 3 already covers; this covers a NULL value.
    mov rax, [rdx + DictEntry.value]
    test rax, rax
    jz .lai_deopt

    ; Hit.  attr_error_pending says a __getattr__ raised an AttributeError
    ; that raise_no_attribute should hand over rather than replace, and every
    ; ordinary lookup clears it -- object.asm calls that "it cannot survive a
    ; lookup".  This is a lookup.
    CLEAR_ATTR_ERROR_PENDING_VM

    ; INCREF the attribute BEFORE releasing the object: the object may hold
    ; the only reference to the dict the attribute lives in.
    INCREF_V_VM rax, rdx
    mov [r13 - 8], rax             ; the attribute replaces the object
    DECREF_V_LEAF rdi, rdx              ; rdi is still the object

    add rbx, 18                    ; skip 9 CACHE entries
    DISPATCH

%ifndef NO_THREADED_IC
.lai_mt:
    VPEEK rdi
    V_TEST_PTR rdi, rax
    ja .lai_deopt_mt

    ; OBJ_LOCK inst pins ob_type and inst_dict against concurrent __class__/__dict__ swaps.
    OBJ_LOCK rdi
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]
    jne .lai_mt_unlock_inst_deopt

    LOAD_INST_DICT rsi, rdi, .lai_mt_unlock_inst_deopt
    test rsi, rsi
    jz .lai_mt_unlock_inst_deopt
    extern dict_type
    lea rax, [rel dict_type]
    cmp [rsi + PyObject.ob_type], rax
    jne .lai_mt_unlock_inst_deopt

    ; Lock order: non-dict instance -> plain dict (strictly leaf, deadlock-free).
    OBJ_LOCK rsi
    movzx r8d, word [rbx + 4]
    cmp r8, [rsi + PyDictObject.dk_nentries]
    jae .lai_mt_unlock_both_deopt
    mov rdx, [rsi + PyDictObject.entries]
    imul r8, r8, DICT_ENTRY_SIZE
    add rdx, r8
    mov r9d, ecx
    shr r9d, 1
    shl r9d, 3
    LOAD_CO_NAMES r10
    mov r9, [r10 + r9]
    cmp r9, [rdx + DictEntry.key]
    jne .lai_mt_unlock_both_deopt
    mov rax, [rdx + DictEntry.value]
    test rax, rax
    jz .lai_mt_unlock_both_deopt

    INCREF_V_VM rax, rdx
    OBJ_UNLOCK rsi
    OBJ_UNLOCK rdi

    CLEAR_ATTR_ERROR_PENDING_VM
    mov [r13 - 8], rax
    DECREF_V_LEAF rdi, rdx
    add rbx, 18
    DISPATCH

.lai_mt_unlock_both_deopt:
    OBJ_UNLOCK rsi
.lai_mt_unlock_inst_deopt:
    OBJ_UNLOCK rdi
    jmp .lai_deopt_mt
%endif

.lai_deopt:
    mov dword [rbx], 0
.lai_deopt_mt:
    ; Deopt into the generic handler with the argument ecx still holds.
    ; Rewinding rbx cannot be done here: LOAD_ATTR's arg is
    ; (name index << 1 | flag) and carries an EXTENDED_ARG as soon as a module
    ; has enough names.
    mov byte [rbx - 2], 106
    jmp op_load_attr
END_FUNC op_load_attr_instance_value


;; ============================================================================
;; op_load_attr_property (77) -> nothing; replaces TOS with the getter's result
;;
;; `self.scale` where scale is a @property.  The generic handler reaches the
;; getter through op_load_attr's whole prologue, instance_getattr,
;; instance_getattr_where, the descriptor protocol, property_descr_get and
;; obj_call_n -- and then obj_call_n builds the frame the ordinary call path
;; builds.  Decomposing m_oo put the entire remaining gap here: a method whose
;; body reads one property cost 45.8ms against CPython's 34.8, where the same
;; body reading a plain attribute instead cost 19.4 against 28.1.  Per access
;; that is about 33ns against CPython's 8.
;;
;; So this does what CPython's LOAD_ATTR_PROPERTY does: guard, then push the
;; getter's frame directly, the way op_call_py_exact_args pushes a call's.  What is
;; NOT taken is the same thing op_call_py_exact_args leaves alone -- eval_frame and
;; the frame allocation.
;;
;; CACHE, 18 bytes:
;;     [+0]   the type's version, 4 bytes
;;     [+4]   the getter, 8 bytes -- a borrowed pointer, as 203's descriptor is
;;     [+12]  spare
;;
;; The version pins the property: a property object cannot be mutated (its
;; tp_setattr takes __doc__ and nothing else) and rebinding the class attribute
;; goes through type_setattr, which stamps a new version and stamps it down
;; every subclass.  So the getter needs no guard of its own -- except that a
;; FUNCTION can be given a different __code__, which is why the code object is
;; read at every hit rather than vetted once.
;;
;; Only flag=0 sites install: a method-style load of a property would have to
;; push [NULL, value], and `obj.prop()` is not a shape worth a second layout.
;;
;; Any getter that is not a plain one-parameter Python function (e.g. defaults,
;; a builtin, or a generator) deopts to the generic LOAD_ATTR path.
;; ============================================================================
LAP_OBJ    equ 8
LAP_RET    equ 16
LAP_ARG    equ 24               ; the oparg, which frame_new's rcx destroys
LAP_FN     equ 32               ; the getter, held across its own frame
LAP_FRMPTR equ 40               ; the getter's PyFrame*, freed after eval_frame
LAP_FRAME  equ 56               ; a handler is entered with rsp 16-aligned, so
                                ; push rbp + 56 brings it back to aligned

DEF_FUNC op_load_attr_property, LAP_FRAME
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .lap_deopt_mt
%else
    jne .lap_mt
%endif
    ; ecx is the oparg and must survive to .lap_deopt, which hands it to
    ; op_load_attr, so nothing before the last guard touches rcx.
    VPEEK rdi                       ; the object; not popped until it is a hit
    V_TEST_PTR rdi, rax
    ja .lap_deopt

    ; Guard 1: the class, in the state the install site vetted it in.  It pins
    ; the property the cached getter came out of, and everything the install
    ; checked about the MRO -- all of that moves only through
    ; type_refresh_attr_flags, which stamps a new version down every subclass.
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]            ; CACHE[+0] = the type's version
    jne .lap_deopt

    ; Guard 2: the getter is still a shape this can run inline -- a plain
    ; Python function of exactly one parameter that does not suspend.  The
    ; property is pinned above, but `fget.__code__ = ...` is a write to the
    ; FUNCTION, which no version covers, so the code object is read here.
    mov rsi, [rbx + 4]              ; CACHE[+4] = the getter
    lea rax, [rel func_type]
    cmp [rsi + PyObject.ob_type], rax
    jne .lap_deopt
    mov rax, [rsi + PyFuncObject.func_code]
    cmp dword [rax + PyCodeObject.co_argcount], 1
    jne .lap_deopt
    cmp dword [rax + PyCodeObject.co_kwonlyargcount], 0
    jne .lap_deopt
    test dword [rax + PyCodeObject.co_flags], \
         CO_VARARGS | CO_VARKEYWORDS | CO_GENERATOR | CO_COROUTINE | \
         CO_ASYNC_GENERATOR
    jnz .lap_deopt

    ; Past the last guard, so rcx is free -- publish frame state before
    ; allocating and entering the getter frame.
    PUBLISH_FRAME
    mov [rbp - LAP_OBJ], rdi
    mov [rbp - LAP_ARG], rcx

    ; The cached getter is BORROWED -- pinned by the type version, which is
    ; enough right up until the getter deletes itself: `del type(self).v`
    ; inside one drops the property, which drops the function whose code this
    ; frame is about to run.  op_call_py_exact_args has the callable's stack
    ; reference for the same window; this has none, so it takes one.
    ; CPython's _PyFrame_PushUnspecialized does the same.
    mov [rbp - LAP_FN], rsi
    INCREF_OBJ_VM rsi, rdx

.lap_after_incref:
    ; The frame, built here rather than by frame_new -- the code object, its
    ; two size fields and the getter's globals are all in hand, and the one
    ; argument is the object.  Same shape as op_call_py_exact_args's, and off the
    ; same datastack: this frame nests exactly as an inline call's does,
    ; because the guards above refuse every shape that could return with it
    ; still live, and it is released unconditionally below.
    ;
    ; It is NOT entered inline -- entry_kind stays FRAME_ENTRY_CALL and
    ; eval_frame is still called -- because this handler's resume has a
    ; __getattr__ fallback in it that the call's does not.
    mov r8d, [rax + PyCodeObject.co_nlocalsplus]
    mov r9d, [rax + PyCodeObject.co_stacksize]
    add r9, r8
    shl r9, 3
    add r9, FRAME_HEADER_SIZE

    mov r11, [r15 + ThreadState.frame_datastack_top]
    lea rdx, [r11 + r9]
    cmp rdx, [r15 + ThreadState.frame_datastack_end]
    ja .lap_frame_slow
    mov [r15 + ThreadState.frame_datastack_top], rdx

.lap_frame_ready:
    ; frame_new's header, minus prev_frame -- eval_frame overwrites that from
    ; eval_saved_r12 a few instructions later, and nothing runs in between.
    ; entry_slots is not written: nothing reads it while entry_kind is
    ; FRAME_ENTRY_CALL.
    mov [r11 + PyFrame.code], rax
    mov rdx, [rsi + PyFuncObject.func_globals]
    mov [r11 + PyFrame.globals], rdx
    mov rdx, [rel builtins_dict_global]
    mov [r11 + PyFrame.builtins], rdx
    mov [r11 + PyFrame.func_obj], rsi
    mov qword [r11 + PyFrame.locals], 0
    mov qword [r11 + PyFrame.instr_ptr], 0
    mov qword [r11 + PyFrame.stack_ptr], 0
    mov qword [r11 + PyFrame.disp_ip], 0
    mov qword [r11 + PyFrame.exc_state], 0
    mov qword [r11 + PyFrame.frame_obj], 0
    mov qword [r11 + PyFrame.gen_owner], 0
    mov dword [r11 + PyFrame.exc_depth], 0
    mov dword [r11 + PyFrame.entry_kind], FRAME_ENTRY_CALL
    mov [r11 + PyFrame.nlocalsplus], r8d
    mov dword [r11 + PyFrame.mon_last_line], -1
    mov dword [r11 + PyFrame.mon_last_off], -1
    lea rdx, [r11 + PyFrame.localsplus]
    lea rcx, [rdx + r8*8]
    mov [r11 + PyFrame.stack_base], rcx

    ; The getter's one parameter is the object, and that store is also this
    ; slot's initialisation -- only the slots beyond it need zeroing.
    mov rdx, [rbp - LAP_OBJ]
    INCREF_V_VM rdx, rcx
    mov [r11 + PyFrame.localsplus], rdx
    mov edx, 1
    cmp edx, r8d
    jae .lap_run
.lap_zero:
    mov qword [r11 + PyFrame.localsplus + rdx*8], 0
    inc edx
    cmp edx, r8d
    jb .lap_zero

.lap_run:
    mov [rbp - LAP_FRMPTR], r11
    mov rdi, r11
    call eval_frame
    mov [rbp - LAP_RET], rax
    mov rdi, [rbp - LAP_FRMPTR]
    call frame_free
    mov rdi, [rbp - LAP_FN]
    call obj_decref

    mov rax, [rbp - LAP_RET]
    test rax, rax
    jnz .lap_have

    ; The getter raised.  An AttributeError out of one is the attribute saying
    ; it is absent, not a failure, and __getattr__ is the hook for exactly
    ; that -- the generic handler asks the same question at .la_prop_call.
    mov rdi, [rbp - LAP_OBJ]
    mov esi, [rbp - LAP_ARG]
    shr esi, 1                      ; the arg is (name index << 1 | flag)
    shl esi, 3
    LOAD_CO_NAMES rcx
    mov rsi, [rcx + rsi]
    extern attr_getattr_hook
    call attr_getattr_hook          ; -> rax = Value; 0 leaves it pending
    test rax, rax
    jz .lap_propagate
.lap_have:

    ; attr_error_pending says a __getattr__ raised an AttributeError that
    ; raise_no_attribute should hand over rather than replace, and every
    ; ordinary lookup clears it.  This is a lookup.
    CLEAR_ATTR_ERROR_PENDING_VM

    mov rdi, [rbp - LAP_OBJ]
    mov [r13 - 8], rax              ; the result replaces the object
    DECREF_V_VM rdi, rdx               ; whose stack reference is now spent
    add rbx, 18                     ; skip 9 CACHE entries
    leave
    DISPATCH

.lap_propagate:
    ; The getter raised.  The object goes, as op_call_py_exact_args releases its
    ; arguments before propagating, and rbx is not advanced: the unwinder
    ; reads the current IP from PyFrame.disp_ip, which DISPATCH set.
    mov rdi, [rbp - LAP_OBJ]
    DECREF_V_VM rdi, rdx
    sub r13, 8
    leave
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.lap_frame_slow:
    ; The region does not exist yet, or has no room: frame_alloc_inline makes
    ; it or falls back to the pool.  Two pushes, so rsp keeps its alignment.
    push rax
    push rax
    mov rdi, r9
    call frame_alloc_inline
    mov r11, rax
    pop rax
    pop rax
    mov rsi, [rbp - LAP_FN]         ; the getter, and r8 with it: both are
    mov r8d, [rax + PyCodeObject.co_nlocalsplus]    ; caller-saved
    jmp .lap_frame_ready

%ifndef NO_THREADED_IC
.lap_mt:
    VPEEK rdi
    V_TEST_PTR rdi, rax
    ja .lap_deopt_mt

    IC_READ_LOCK_VM
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]
    jne .lap_mt_rcu_deopt

    mov rsi, [rbx + 4]
    lea rax, [rel func_type]
    cmp [rsi + PyObject.ob_type], rax
    jne .lap_mt_rcu_deopt
    mov rax, [rsi + PyFuncObject.func_code]
    cmp dword [rax + PyCodeObject.co_argcount], 1
    jne .lap_mt_rcu_deopt
    cmp dword [rax + PyCodeObject.co_kwonlyargcount], 0
    jne .lap_mt_rcu_deopt
    test dword [rax + PyCodeObject.co_flags], \
         CO_VARARGS | CO_VARKEYWORDS | CO_GENERATOR | CO_COROUTINE | \
         CO_ASYNC_GENERATOR
    jnz .lap_mt_rcu_deopt
    INCREF_OBJ_VM rsi, rdx
    IC_READ_UNLOCK_VM

    PUBLISH_FRAME
    mov [rbp - LAP_OBJ], rdi
    mov [rbp - LAP_ARG], rcx
    mov [rbp - LAP_FN], rsi
    jmp .lap_after_incref

.lap_mt_rcu_deopt:
    IC_READ_UNLOCK_VM
    jmp .lap_deopt_mt
%endif

.lap_deopt:
    mov dword [rbx], 0
.lap_deopt_mt:
    ; LOAD_ATTR's arg is (name index << 1 | flag) and carries an EXTENDED_ARG
    ; as soon as a module has enough names, so this jumps with ecx rather than
    ; rewinding rbx.  Nothing has been popped.
    mov byte [rbx - 2], 106
    leave
    jmp op_load_attr
END_FUNC op_load_attr_property

;; ============================================================================
;; op_store_attr_instance_value (113) -> nothing; stores and pops both operands
;;
;; `self.x = v` where x already exists in the instance dict.  The generic
;; handler builds an 88-byte frame, saves the exception state, walks the MRO
;; for a data descriptor, calls tp_setattr, and instance_setattr then walks the
;; same MRO again before reaching dict_set, which hashes the name and probes.
;; This writes the entry in place.
;;
;; CACHE, 8 bytes -- STORE_ATTR's four entries, which held nothing until now:
;;     [+0]  the type's version, 4 bytes
;;     [+4]  the dense index into the instance dict's entry array, 2 bytes
;;     [+6]  spare
;;
;; Eight bytes is why the version exists.  LOAD_ATTR_INSTANCE has eighteen and
;; spends ten of them on a type POINTER plus the class dict's version; there is
;; no room for that here, and a four-byte version answers both questions at
;; once -- it names one type in one state of its dict.
;;
;; What the version stands in for: the install site below checks that
;; tp_setattr is instance_setattr and that no data descriptor is in the MRO,
;; and records the version that was true when it did.  Either of those can only
;; change through type_setattr, which runs type_install_slots and then
;; type_refresh_attr_flags, which stamps a new version -- and stamps it down
;; every subclass too.  So a matching version means both still hold.
;;
;; The INDEX is not trusted, exactly as it is not on the load side: two
;; instances of one class can have different dict layouts, so the key at that
;; slot is compared against co_names[arg] by pointer, which makes the write
;; self-validating.
;;
;; dk_version is deliberately NOT bumped.  dict_set bumps it on every write
;; including a rebind, which is why a store-side cache cannot guard on it; an
;; in-place update of a value changes neither the layout nor the size, and
;; nothing guards on an instance dict's version anyway.
;; ============================================================================
DEF_FUNC_BARE op_store_attr_instance_value
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .sai_deopt_mt
%else
    jne .sai_mt
%endif
    ; ecx is the oparg and must survive to .sai_deopt, so nothing before it
    ; touches rcx.  Stack: ... value, obj -- obj on top.
    mov rdi, [r13 - 8]              ; the object
    V_TEST_PTR rdi, rax
    ja .sai_deopt

    ; Guard 1: the type, in the state the install site vetted it in.
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]            ; CACHE[+0] = version
    jne .sai_deopt

    ; Guard 2: there is an instance dict, and the cached slot is inside the
    ; part of its dense array that has ever been used.
    LOAD_INST_DICT rsi, rdi, .sai_deopt
    test rsi, rsi
    jz .sai_deopt
    movzx r8d, word [rbx + 4]       ; CACHE[+4] = dense index
    cmp r8, [rsi + PyDictObject.dk_nentries]
    jae .sai_deopt

    ; Guard 3: that slot still holds THIS name, compared by pointer.
    mov rdx, [rsi + PyDictObject.entries]
    imul r8, r8, DICT_ENTRY_SIZE
    add rdx, r8                     ; rdx = the entry
    mov r9d, ecx                    ; the oparg, untouched
    shl r9d, 3
    LOAD_CO_NAMES r10
    mov r9, [r10 + r9]
    cmp r9, [rdx + DictEntry.key]
    jne .sai_deopt

    ; Guard 4: it is not a hole.  Filling one would have to move
    ; dk_nentries and ob_size, which is dict_set's job, not this one's.
    cmp qword [rdx + DictEntry.value], 0
    je .sai_deopt

    ; Guard 5: the collector can see this dict, or the value cannot make a
    ; cycle anyway.
    ;
    ; A dict enters a generation lazily, the first time dict_set is given a
    ; key or value worth tracing -- dict_maybe_track does it, and an in-place
    ; write here does not go near dict_set.  An instance whose __init__ only
    ; assigned numbers therefore has an UNTRACKED dict, and writing the first
    ; object reference into it inline left the collector unable to see the
    ; reference at all: two nodes pointing at each other through such a dict
    ; were never collected and their __del__ never ran.
    ;
    ; Storing an immediate cannot create a cycle, so it is safe either way and
    ; keeps the ordinary `p.x = i` loop on the fast path.  A pointer into an
    ; untracked dict goes the long way round, and the dict_set it lands in
    ; tracks the dict, so the site is back on the fast path next time.
    cmp qword [rsi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .sai_tracked
    test dword [rsi + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    jnz .sai_tracked
    mov rax, [r13 - 16]
    V_TEST_PTR rax, r9              ; r9, not rcx: this branch can deopt, and
                                    ; the deopt hands ecx to op_store_attr
    jbe .sai_deopt
.sai_tracked:

    ; Hit.  Past the last guard, so rcx is free.
    mov rsi, [r13 - 16]             ; the value, owned by the stack
    mov rax, [rdx + DictEntry.value]
    mov [rdx + DictEntry.value], rsi ; the dict takes the stack's reference
    sub r13, 16                     ; both operands are consumed

    ; Carry the object across DECREF_V_LEAF in r14 (free callee-saved scratch).
    mov r14, rdi
    DECREF_V_LEAF rax, rcx            ; the value that was there
    DECREF_V_LEAF r14, rcx            ; the object's stack reference

    add rbx, 8                      ; skip 4 CACHE entries
    DISPATCH

%ifndef NO_THREADED_IC
.sai_mt:
    mov rdi, [r13 - 8]
    V_TEST_PTR rdi, rax
    ja .sai_deopt_mt

    OBJ_LOCK rdi
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]
    jne .sai_mt_unlock_inst_deopt

    LOAD_INST_DICT rsi, rdi, .sai_mt_unlock_inst_deopt
    test rsi, rsi
    jz .sai_mt_unlock_inst_deopt
    extern dict_type
    lea rax, [rel dict_type]
    cmp [rsi + PyObject.ob_type], rax
    jne .sai_mt_unlock_inst_deopt

    OBJ_LOCK rsi
    movzx r8d, word [rbx + 4]
    cmp r8, [rsi + PyDictObject.dk_nentries]
    jae .sai_mt_unlock_both_deopt
    mov rdx, [rsi + PyDictObject.entries]
    imul r8, r8, DICT_ENTRY_SIZE
    add rdx, r8
    mov r9d, ecx
    shl r9d, 3
    LOAD_CO_NAMES r10
    mov r9, [r10 + r9]
    cmp r9, [rdx + DictEntry.key]
    jne .sai_mt_unlock_both_deopt
    cmp qword [rdx + DictEntry.value], 0
    je .sai_mt_unlock_both_deopt

    cmp qword [rsi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .sai_mt_tracked
    test dword [rsi + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    jnz .sai_mt_tracked
    mov rax, [r13 - 16]
    V_TEST_PTR rax, r9
    jbe .sai_mt_unlock_both_deopt
.sai_mt_tracked:
    mov r8, [r13 - 16]
    mov rax, [rdx + DictEntry.value]
    mov [rdx + DictEntry.value], r8
    mov r10d, [rsi + PyDictObject.dk_flags]
    OBJ_UNLOCK rsi
    OBJ_UNLOCK rdi

    sub r13, 16
    test r10d, DICT_FLAG_IC_SHARED
    jnz .sai_mt_quiesce
.sai_mt_decref:
    mov r14, rdi
    DECREF_V_LEAF rax, rcx
    DECREF_V_LEAF r14, rcx
    add rbx, 8
    DISPATCH

.sai_mt_quiesce:
    ; Rare: instance __dict__ was also used as an IC-shared globals dict.
    PUBLISH_FRAME
    push rax
    push rdi                        ; 2 pushes = 16-aligned
    extern ic_read_quiesce
    call ic_read_quiesce
    pop rdi
    pop rax
    jmp .sai_mt_decref

.sai_mt_unlock_both_deopt:
    OBJ_UNLOCK rsi
.sai_mt_unlock_inst_deopt:
    OBJ_UNLOCK rdi
    jmp .sai_deopt_mt
%endif

.sai_deopt:
    mov dword [rbx], 0
.sai_deopt_mt:
    ; STORE_ATTR's arg is a name index and carries an EXTENDED_ARG as soon as a
    ; module has enough names, so the deopt jumps with ecx rather than
    ; rewinding rbx.  Nothing has been popped.
    ;
    ; Back off re-specialization so sites that cannot hit (such as STORE_ATTR
    ; in __init__ on fresh empty instance dicts, where guard 2 always misses)
    ; skip STS_BACKOFF_N executions instead of thrashing the bytecode buffer.
    mov word [rbx + 6], 63          ; STS_BACKOFF_N, in src/opcodes/load.asm
    mov byte [rbx - 2], OP_STORE_ATTR
    jmp op_store_attr
END_FUNC op_store_attr_instance_value


;; ============================================================================
;; op_store_attr_slot (148) -> nothing; writes TOS1 into TOS's __slots__ slot
;;
;; `self.x = v` where x is a __slots__ member.  STORE_ATTR_INSTANCE cannot
;; serve it and must not try -- a member descriptor is a data descriptor, and
;; that handler writes into the instance dict, which a slotted class does not
;; have.  So a class with __slots__ specialized NOTHING: every store ran the
;; generic handler, and callgrind put three type_lookup_cached calls and
;; instance_setattr's own walk behind each one.  Two stores in an __init__
;; were a fifth of a `C(1, 2)` construction loop.
;;
;; A slot is simpler than a dict entry, and the cache is simpler with it: the
;; offset is fixed by the CLASS, so there is no index to distrust and no key
;; to compare.  One version guard answers everything -- that tp_setattr is
;; instance_setattr, that this name resolves to a member descriptor of this
;; class, and that its md_offset is the cached one.  All three move only
;; through type_setattr, which runs type_refresh_attr_flags, which stamps a
;; new version down every subclass.
;;
;; CACHE, 8 bytes -- STORE_ATTR's four entries, laid out as 240's are:
;;     [+0]   the type's version, 4 bytes
;;     [+4]   md_offset, a SIGNED 16-bit byte offset.  Signed because a str
;;            subclass addresses its slots from the tail with a negative one;
;;            16-bit because [+6] is the backoff counter 240 defined, and the
;;            install site refuses an offset that does not fit.
;;     [+6]   the deopt backoff counter
;; ============================================================================
DEF_FUNC_BARE op_store_attr_slot
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .sas_deopt_mt
%else
    jne .sas_mt
%endif
    ; ecx is the oparg and must survive to .sas_deopt, which hands it to
    ; op_store_attr -- so nothing below touches rcx until the last guard has
    ; passed.  Stack: ... value, obj -- obj on top.
    mov rdi, [r13 - 8]              ; the object
    V_TEST_PTR rdi, rax
    ja .sas_deopt

    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]            ; CACHE[+0] = version
    jne .sas_deopt

    ; Hit.  Past the last guard, so rcx is free.
    movsx rdx, word [rbx + 4]       ; CACHE[+4] = md_offset, signed
    SLOT_ADDR rsi, rdi, rdx         ; rsi = &slot

    mov r8, [r13 - 16]              ; the value, owned by the stack
    mov rax, [rsi]                  ; whatever the slot held, 0 when unset
    mov [rsi], r8                   ; the slot takes the stack's reference
    sub r13, 16                     ; both operands are consumed

    ; Carry the object across DECREF_V_LEAF in r14 (free callee-saved scratch).
    mov r14, rdi
    DECREF_V_LEAF rax, rcx           ; NULL-safe: the slot may never have been set
    DECREF_V_LEAF r14, rcx            ; the object's stack reference

    add rbx, 8                      ; skip 4 CACHE entries
    DISPATCH

%ifndef NO_THREADED_IC
.sas_mt:
    mov rdi, [r13 - 8]
    V_TEST_PTR rdi, rax
    ja .sas_deopt_mt

    OBJ_LOCK rdi
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]
    jne .sas_mt_unlock_deopt

    movsx rdx, word [rbx + 4]
    SLOT_ADDR rsi, rdi, rdx
    mov r8, [r13 - 16]
    mov rax, [rsi]
    mov [rsi], r8
    OBJ_UNLOCK rdi

    sub r13, 16
    mov r14, rdi
    DECREF_V_LEAF rax, rcx
    DECREF_V_LEAF r14, rcx
    add rbx, 8
    DISPATCH

.sas_mt_unlock_deopt:
    OBJ_UNLOCK rdi
    jmp .sas_deopt_mt
%endif

.sas_deopt:
    mov dword [rbx], 0
.sas_deopt_mt:
    ; As 240's: STORE_ATTR's arg carries an EXTENDED_ARG as soon as a module
    ; has enough names, so the deopt jumps with ecx rather than rewinding rbx.
    ; Nothing has been popped.
    mov word [rbx + 6], 63          ; STS_BACKOFF_N, in src/opcodes/store.asm
    mov byte [rbx - 2], OP_STORE_ATTR
    jmp op_store_attr
END_FUNC op_store_attr_slot

;; ============================================================================
;; code_quicken(rdi = PyCodeObject*) -> nothing
;;
;; One-shot linear quickening pass called from op_resume on first execution
;; (when eval_hook_mask == 0; serialized by ic_spec_lock when rt_threaded != 0).
;; Rewrites only the FIRST opcode byte of empirically hottest adjacent pairs
;; (leaving the second instruction intact so mid-pair jump targets stay valid
;; and code_despecialize_buf restores canonical bytecode byte-for-byte):
;;
;;   LOAD_FAST  + LOAD_FAST     -> OP_LOAD_FAST_LOAD_FAST (214)
;;   STORE_FAST + LOAD_FAST     -> OP_STORE_FAST_LOAD_FAST (215)
;;   LOAD_FAST  + LOAD_CONST    -> OP_LOAD_FAST_LOAD_CONST (216)
;;   STORE_FAST + JUMP_BACKWARD -> OP_STORE_FAST_JUMP_BACKWARD (217)
;;   LOAD_CONST + STORE_FAST    -> OP_LOAD_CONST_STORE_FAST (218)
;;
;; Never fuses across EXTENDED_ARG (144), and leaves STORE_FAST untouched when
;; immediately preceded by FOR_ITER (93) or BINARY_OP +/- (122) so runtime
;; specialization can form FOR_ITER_RANGE_STORE_FAST / ADD/SUB_INT_STORE_FAST.
;; Publishes co_quickened = 1 LAST so concurrent readers never observe partial
;; quickening.
;; ============================================================================
global code_quicken
DEF_FUNC_BARE code_quicken
    push rdi                        ; save PyCodeObject* for release publish
    lea r8, [rdi + PyCodeObject.co_code]
    mov r9d, [rdi + PyCodeObject.co_code_len]
    HG_DISABLE_CHECKING_REG r8, r9
    xor ecx, ecx                    ; byte offset i
    xor r10d, r10d                  ; prev_was_ext
    xor r11d, r11d                  ; skip_store_fuse (prev was FOR_ITER or ADD/SUB)
    lea rdi, [rel cq_stride]

.cq_loop:
    lea rax, [rcx + 2]
    cmp rax, r9
    ja .cq_done
    movzx eax, byte [r8 + rcx]      ; op
    movzx edx, byte [r8 + rcx + 1]  ; arg

    cmp eax, OP_EXTENDED_ARG
    je .cq_ext

    test r10d, r10d
    jnz .cq_skip_ext

    lea rsi, [rcx + 4]
    cmp rsi, r9
    ja .cq_advance

    cmp eax, OP_LOAD_FAST
    je .cq_load_fast
    cmp eax, OP_STORE_FAST
    je .cq_store_fast
    cmp eax, OP_LOAD_CONST
    je .cq_load_const
    jmp .cq_advance

.cq_load_fast:
    movzx esi, byte [r8 + rcx + 2]  ; next op
    cmp esi, OP_LOAD_FAST
    je .cq_emit_lflf
    cmp esi, OP_LOAD_CONST
    je .cq_emit_lflc
    jmp .cq_advance
.cq_emit_lflf:
    mov byte [r8 + rcx], OP_LOAD_FAST_LOAD_FAST
    add rcx, 4
    xor r11d, r11d
    jmp .cq_loop
.cq_emit_lflc:
    mov byte [r8 + rcx], OP_LOAD_FAST_LOAD_CONST
    add rcx, 4
    xor r11d, r11d
    jmp .cq_loop

.cq_store_fast:
    test r11d, r11d
    jnz .cq_advance                 ; leave STORE_FAST for FOR_ITER / ADD/SUB_INT fusion
    movzx esi, byte [r8 + rcx + 2]
    cmp esi, OP_LOAD_FAST
    je .cq_emit_sflf
    cmp esi, OP_JUMP_BACKWARD
    je .cq_emit_sfjb
    jmp .cq_advance
.cq_emit_sflf:
    mov byte [r8 + rcx], OP_STORE_FAST_LOAD_FAST
    add rcx, 4
    xor r11d, r11d
    jmp .cq_loop
.cq_emit_sfjb:
    mov byte [r8 + rcx], OP_STORE_FAST_JUMP_BACKWARD
    add rcx, 4
    xor r11d, r11d
    jmp .cq_loop

.cq_load_const:
    movzx esi, byte [r8 + rcx + 2]
    cmp esi, OP_STORE_FAST
    jne .cq_advance
    mov byte [r8 + rcx], OP_LOAD_CONST_STORE_FAST
    add rcx, 4
    xor r11d, r11d
    jmp .cq_loop

.cq_ext:
    mov r10d, 1
    xor r11d, r11d
    add rcx, 2
    jmp .cq_loop

.cq_skip_ext:
    xor r10d, r10d
.cq_advance:
    xor r11d, r11d
    cmp eax, OP_FOR_ITER
    je .cq_mark_skip
    cmp eax, OP_BINARY_OP
    jne .cq_step
    cmp edx, NB_ADD
    je .cq_mark_skip
    cmp edx, NB_SUBTRACT
    je .cq_mark_skip
    cmp edx, NB_INPLACE_ADD
    je .cq_mark_skip
    cmp edx, NB_INPLACE_SUBTRACT
    jne .cq_step
.cq_mark_skip:
    mov r11d, 1
.cq_step:
    movzx esi, byte [rdi + rax]
    add rcx, rsi
    jmp .cq_loop

.cq_done:
    pop rdi
    mov dword [rdi + PyCodeObject.co_quickened], 1
    ret
END_FUNC code_quicken

;; ============================================================================
;; op_load_fast_load_fast (214) -> nothing; pushes locals[ecx], locals[next_arg]
;; ============================================================================
DEF_FUNC_BARE op_load_fast_load_fast
    mov rax, [r12 + PyFrame.localsplus + rcx*8]
    movzx edx, byte [rbx + 1]
    mov r14, [r12 + PyFrame.localsplus + rdx*8]
    INCREF_V_VM rax, r8
    INCREF_V_VM r14, r8
    mov [r13], rax
    add r13, 8
    add rbx, 2
    DISPATCH_S1
END_FUNC op_load_fast_load_fast

;; ============================================================================
;; op_store_fast_load_fast (215) -> nothing; stores TOS into ecx, pushes next_arg
;; ============================================================================
DEF_FUNC_BARE op_store_fast_load_fast
    VPOP rax
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    DECREF_V_LEAF rdi, r9
    movzx edx, byte [rbx + 1]
    mov r14, [r12 + PyFrame.localsplus + rdx*8]
    INCREF_V_VM r14, r9
    add rbx, 2
    DISPATCH_S1
END_FUNC op_store_fast_load_fast

;; ============================================================================
;; op_load_fast_load_const (216) -> nothing; pushes locals[ecx], co_consts[next]
;; ============================================================================
DEF_FUNC_BARE op_load_fast_load_const
    mov rax, [r12 + PyFrame.localsplus + rcx*8]
    movzx edx, byte [rbx + 1]
    mov r14, [r15 + ThreadState.eval_co_consts]
    mov r14, [r14 + rdx*8]
    INCREF_V_VM rax, r8
    INCREF_V_VM r14, r8
    mov [r13], rax
    add r13, 8
    add rbx, 2
    DISPATCH_S1
END_FUNC op_load_fast_load_const

;; ============================================================================
;; op_store_fast_jump_backward (217) -> nothing; stores TOS, jumps backward
;; ============================================================================
DEF_FUNC_BARE op_store_fast_jump_backward
    VPOP rax
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    DECREF_V_LEAF rdi, r9
    movzx ecx, byte [rbx + 1]
    add rbx, 2
    shl ecx, 1
    sub rbx, rcx
    CHECK_EVAL_SIGNALS
    DISPATCH
END_FUNC op_store_fast_jump_backward

;; ============================================================================
;; op_load_const_store_fast (218) -> nothing; stores co_consts[ecx] into next_arg
;; ============================================================================
DEF_FUNC_BARE op_load_const_store_fast
    mov rax, [r15 + ThreadState.eval_co_consts]
    mov rax, [rax + rcx*8]
    INCREF_V_VM rax, r8
    movzx edx, byte [rbx + 1]
    mov rdi, [r12 + PyFrame.localsplus + rdx*8]
    mov [r12 + PyFrame.localsplus + rdx*8], rax
    add rbx, 2                      ; disp_ip = rbx - 2 = STORE_FAST's exact IP
    DECREF_V_LEAF rdi, r9
    DISPATCH
END_FUNC op_load_const_store_fast

section .rodata
; Total byte stride (2 + 2*cache_entries) for opcodes 0..255 (CPython 3.12 +
; already-specialized opcodes).  Used by code_quicken to step past CACHE words.
cq_stride:
    db  2,  2,  2,  2,  2,  2,  4,  4,  2,  2,  4,  2,  2,  4,  4,  2  ;   0.. 15
    db  4,  2,  4,  2,  2,  4,  4,  8,  2,  4,  2,  2,  8,  2,  2,  2  ;  16.. 31
    db  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2  ;  32.. 47
    db  2,  2,  2,  2,  2,  2,  2,  2,  2,  4,  4,  2,  4,  2,  4,  2  ;  48.. 63
    db  4,  2,  2,  2,  2,  2,  2,  2,  2, 20,  2,  2,  2, 20,  2,  2  ;  64.. 79
    db  2, 20, 20,  2,  2,  2,  2,  2,  2,  2,  2,  2,  4,  4,  2, 10  ;  80.. 95
    db  2,  2,  2,  2,  2,  2,  2,  2,  2,  2, 20,  4,  2,  2,  2, 10  ;  96..111
    db 10, 10,  2,  2, 10,  2,  2,  2,  2,  2,  4,  4,  2,  2,  2,  2  ; 112..127
    db  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  4,  2,  2  ; 128..143
    db  2,  2,  2,  2, 10,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2  ; 144..159
    db  4,  4,  2,  2,  2,  2,  4,  4,  2,  2,  2,  8,  2,  2,  2,  2  ; 160..175
    db  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2  ; 176..191
    db  2,  2,  2,  2,  2,  2,  2,  2,  4,  4,  4,  4,  4,  4,  4,  4  ; 192..207
    db  4,  4,  4,  4,  4,  4,  2,  2,  2,  2,  2,  4,  4,  4,  2,  2  ; 208..223
    db  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2  ; 224..239
    db  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2,  2  ; 240..255
section .text
