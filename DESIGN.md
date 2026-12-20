# Design

Architecture, runtime contracts, and non-obvious invariants of apython, a
Python 3.12 bytecode VM and source compiler in x86-64 NASM assembly.

Related documents: [doc/asm-style.md](doc/asm-style.md) for assembly
conventions and the macro API, [doc/valuebox.md](doc/valuebox.md) for the
`Value` encoding, [CONTRIBUTING.md](CONTRIBUTING.md) for building, testing, and
debugging.

## System overview

```text
  script.py --> src/compiler/ ---+
                                 +--> PyCodeObject --> eval loop
  mod.pyc ----> src/marshal.asm -+                     src/eval.asm
                                                       src/opcodes/
                                                            |
        +-----------------------+---------------------------+
        v                       v                           v
  object model            runtime services            built-in modules
  src/pyo/                allocator, GC, threads,     src/modules/
  src/methods/            import, tracebacks          lib/*.py stand-ins
  src/builtins/           src/*.asm                   stdlib/ (CPython Lib/)
        |                       |                           |
        +-----------------------+---------------------------+
                                v
        Linux syscalls, libc/pthreads, libgmp, system C libraries
```

There is no CPython runtime in the process. apython owns everything CPython
implements in C: the interpreter, the object model, and the extension modules.
The Python half of the standard library is CPython's, unmodified.

Trade-offs that shape the rest of this document:

- **Assembly, no JIT.** Speed comes from a compact value representation, a
  direct-threaded loop, inline caches, and tight hot paths. The cost is that
  NASM checks nothing, so a static linter and binary probes stand in for a
  type system and an ABI checker.
- **Free-threaded from the start.** There is no GIL to fall back on. Every
  mutable container carries a lock, and every cache has a concurrent-reader
  story. Single-threaded programs pay one predictable branch per lock.
- **CPython is the specification.** Behavior is judged by CPython's own tests,
  and bytecode, `.pyc` format, and opcode metadata are CPython 3.12's.
  [doc/divergences.md](doc/divergences.md) records where apython differs.

### Source map

| Path | Holds |
|------|-------|
| `src/eval.asm`, `src/opcodes/` | Dispatch loop, opcode handlers, exception unwinder, quickening |
| `src/pyo/` | Core object types; large types have a subdirectory |
| `src/methods/` | Methods of built-in types. Basenames mirror `src/pyo/`: `methods/dict.asm` is dict's methods, `pyo/dict/` is the dict core |
| `src/builtins/`, `src/buildclass/` | Built-in functions and class construction |
| `src/modules/` | Native built-in modules and C-library shims; `table.asm` is the one registry |
| `src/compiler/` | Source compiler, table generators, and `lint.py` |
| `src/include/` | Struct layouts (`object.inc`, `threadstate.inc`) and macros (`macros.inc`, `value.inc`, `sync.inc`) |
| `src/*.asm` | Runtime services: allocator, GC, synchronization, import, marshal, slots, tracebacks, tracing |
| `stdlib/`, `lib/` | CPython's `Lib/`, and Python stand-ins for its C modules |
| `vendor/` | libmpdec, unmodified C, built and linked in under `decimal` |

No hand-written `.asm` file exceeds 128 KB; split a file along an existing
seam before it reaches the cap.

## Values and objects

A Python value is one 64-bit NaN-boxed `Value` word: a raw heap pointer, an
offset-encoded float, or an immediate integer. See
[doc/valuebox.md](doc/valuebox.md).

Every heap object begins with the 24-byte `PyObject` header (`OB_HEAD` in
`src/include/object.inc`):

| Offset | Field | Meaning |
|--------|-------|---------|
| `+0` | `ob_ref_local` | Owner thread's non-atomic refcount |
| `+4` | `ob_ref_shared` | Atomic remote refcount `<< 2`, plus merged and queued flag bits |
| `+8` | `ob_tid` | Owner thread ID; `0` = immortal, with reserved values for merged and sharded |
| `+12` | `ob_mutex` | Per-object 32-bit futex lock |
| `+16` | `ob_type` | `PyTypeObject*` |

Layout facts that code elsewhere depends on:

- **`PyStrObject`** stores NUL-terminated UTF-8 with both a byte length
  (`ob_size`) and a code-point length (`ob_length`). They are equal for ASCII,
  which is the fast path. Every new string sets both.
- **`DictEntry`** is occupied iff `key != 0`, empty iff `key == 0 && hash ==
  0`, and a tombstone iff `key == 0 && hash == -1`.
- **`PyIntObject`** is an immutable sign-magnitude limb array behind a
  read-only `mpz_t` view.
- **`PyFrame`** holds `localsplus` as a variable-size `Value[]`. Its `disp_ip`
  and `disp_sp` fields are published lazily (see below).
- **`PyCodeObject.co_code`** is a mutable inline bytecode buffer; quickening
  and inline caches rewrite it in place.
- **Weak references** hold a borrowed referent that is zeroed on death. Links
  live in a side table, and `obj_dealloc` consults it only while any weak
  reference is live.

### Instance attributes

The `__dict__` word of a plain instance (a header and that word: no
`__slots__`, no builtin base) is 0, a dict, or a tagged pointer to an
`InstValues` block that holds only the values. The names are in the type's
`InstKeys`, which only grows, so an index means the same name for the life of
the type, and a block always holds the type's first names in order
(`src/pyo/instance_values.asm`).

- `LOAD_INST_DICT` replaces a block by a private dict, so code that uses it
  needs to know nothing of blocks. Only hot paths read the word with
  `LOAD_INST_WORD` and handle the block themselves.
- Blocks are made and changed only while the process has one thread. With
  more, they are only exchanged for dicts, under a lock.
- The dict that replaces a block has the same order, so an index in an inline
  cache (`IC_INDEX_IN_KEYS`) is good for both.
- A method cache records at install time whether the name is in `InstKeys`.
  Adding a name there that the type defines changes the type's version.

## Eval loop

Callee-saved registers hold VM state across the direct-threaded dispatch loop:

| Register | Role |
|----------|------|
| `rbx` | Bytecode IP, already advanced past the 2-byte instruction word |
| `r12` | Current frame (`PyFrame*`) |
| `r13` | Value stack top (`Value[]`) |
| `r14` | Cached top-of-stack `Value` in State 1; free scratch in State 0 handlers |
| `r15` | Current `ThreadState*`, pinned across the loop |
| `ecx` | Opcode argument on handler entry |

- **Two-state stack cache.** State 0 (`opcode_table`) keeps the whole operand
  stack in memory. State 1 (`opcode_table_s1`) keeps the top of stack live in
  `r14` across hot loads, stores, arithmetic, compare-jumps, subscripts, and
  attribute caches. An opcode without a State 1 handler spills through an
  `S1_SPILL` stub. Cold paths materialize `r14` with `PUBLISH_FRAME` first, so
  the GC, tracebacks, and the unwinder only ever see State 0.
- **Lazy state publication.** `DISPATCH` does not store the frame's `disp_ip`
  and `disp_sp` on each instruction. Pure-leaf handlers skip both stores;
  every other handler runs `PUBLISH_FRAME` before any `VPOP`, `call`, or
  `RAISE`. The `*_LEAF` decref macros publish `disp_ip` only on the cold path
  that deallocates. The unwinder reads both fields from the frame named by
  `ThreadState.eval_saved_r12`.
- **`r15`-addressed hot state.** Handlers reach `co_names`, `co_consts`, and
  refcount state through `r15` with the `*_VM` macros, because `gs:`
  addressing has about twice the load latency. Ordinary functions use the
  `gs:` forms.
- **Hot and cold layout.** Refcount macros keep only the owner and immortal
  paths inline; remote, sharded, and dealloc arms go to `.text.unlikely`. The
  dispatch loop and all handlers share `.text.hot`, so they share pages and
  iTLB entries. Read-mostly interpreter globals share one cache line, and the
  writable `eval_breaker` has its own.
- **Absolute dispatch.** `DISPATCH` ends in `jmp [opcode_table + rax*8]`: the
  image links `-no-pie`, so the table base is a 32-bit displacement and each
  dispatch makes one load. It is the tree's only absolute memory reference;
  everything else is rip-relative.
- **Quickening and superinstructions.** On a code object's first execution,
  `code_quicken` fuses hot adjacent instruction pairs. The second instruction
  stays intact so a jump into the middle of a pair remains valid.
- **Inline caches.** Specialized handlers rewrite the opcode byte in place and
  deoptimize by writing the generic byte back. Handlers skip CPython 3.12's
  inline `CACHE` words, and guards key on the type version, never the type
  pointer, because an address is reused and a version is not.
- **Tracing and monitoring.** `sys.settrace`, `sys.setprofile`, and PEP 669
  `sys.monitoring` gate through `eval_hook_mask`, so the disabled cost is
  zero. Setting the first hook copies both dispatch tables to
  `opcode_table_real` and points every live entry at `eval_hook_thunk`;
  clearing the last copies them back. The thunk un-fuses superinstructions
  and de-specializes call and iteration opcodes so every event is observed,
  then reaches the handler through `opcode_table_real`.
- **Frames for `perf`.** A Python call normally pushes no machine frame, so a
  profiler sees one eval loop. With `-X perf` or
  `sys.activate_stack_trampoline("perf")`, `eval_frame_inline` makes each call a
  real one through a few bytes of code that belong to its code object, which
  `/tmp/perf-PID.map` names (`src/perf.asm`).

## Per-thread state

Interpreter state that CPython keeps per thread (the pending and handled
exceptions, recursion counters, frame stack, trace hooks, allocator caches,
and the refcount merge queue) lives in `struc ThreadState`
(`src/include/threadstate.inc`), reached through the `gs` segment base.

`lea` ignores segment overrides, so take a field's address with `TS_LEA`.
Handlers use the pinned `r15` instead of `gs:`.

## Free-threaded runtime

Threads are pthreads running bytecode in parallel
(`sys._is_gil_enabled() == False`). `src/sync.asm` holds the synchronization
core, `src/attach.asm` thread attachment and fork safety, and
`src/shutdown.asm` interpreter teardown.

- **The `rt_threaded` gate.** A global flag stays `0` until a second thread
  or a foreign `ctypes` callback exists, and returns to `0` when all workers
  join. Every leaf lock and every detach around a blocking call is a single
  untaken branch while it is `0`, which preserves single-threaded speed.
- **Biased reference counting.** The owning thread increments and decrements
  `ob_ref_local` non-atomically. Other threads update `ob_ref_shared`
  atomically; a remote decrement that goes negative queues the object to its
  owner for merging, or merges it on the spot if the owner is detached. Shared
  callables, types, and descriptors move to per-thread refcount shards to
  avoid contention, and then die only at a collection; nested functions never
  do, since they are made to be dropped. A code constant that several threads
  load is sharded too (`rc_share_const_p`), if its type cannot run code when it
  dies. Static singletons, built-in methods,
  and interned strings are immortal.
- **Finalizers and held locks.** CPython runs a finalizer in the thread that
  dropped the last reference. Here a merge runs it in the owner, which may hold
  a Python lock the finalizer wants. `ThreadState.ts_locks_held` counts those
  locks, and an owner merges (`brc_drain_if_safe`) only when it holds none;
  releasing the last raises `EB_BRC_MERGE` again. A lock that another thread
  releases is a signal, not mutual exclusion, and stops being counted. Enter a
  wait of unbounded length through `ALLOW_THREADS_BEGIN_WAIT` or
  `BLOCKING_WAIT_CALL`, which merge first: an object still queued when its
  owner blocks outlives its last reference for the whole wait.
- **Adaptive asymmetric biased object locks.** `OBJ_LOCK` guards each mutable
  container and user instance as a strictly leaf critical section (never held
  across a Python callback, a blocking syscall, or a decref that may reach
  zero; container, dunder, type cache, and weakref lookups therefore return
  owned references). On Linux kernels supporting `MEMBARRIER_CMD_PRIVATE_EXPEDITED`,
  the owning thread acquires and releases an unshared object with zero atomics
  by publishing its pointer in a fixed per-thread `ts_biased_objs` slot and
  checking `(ob_tid, ob_mutex)` against `ts_bias_match`. First non-owner access
  atomically inflates `ob_mutex` to a direct futex, executes `membarrier`, and
  drains any active owner slot. Producers whose objects cross the revocation
  threshold are bulk-revoked so future allocations start pre-inflated and
  pre-existing handed-off objects inflate without further `membarrier` IPIs.
- **Concurrent inline caches and type cache.** Inline caches (including
  `OP_LOAD_ATTR_SLOT` for `__slots__` reads and `OP_LOAD_ATTR_MODULE`) stay active with threads running.
  Cold installs serialize under `ic_spec_lock` and publish once. Lock-free
  readers bracket IC and seqlock-guarded `type_lookup_cached` reads with
  `ts_ic_active` (`IC_READ_LOCK_VM`), a thread-local store; rare mutators
  (`type_setattr`, `__class__` assignment, writes to shared dicts) call
  `ic_read_quiesce()`, which uses `membarrier` to wait out readers. This makes
  the common read nearly free and moves the cost to mutation.
- **Thread-private GC gen0 and stop-the-world safepoints.** Newly tracked
  objects owned by a single thread live on that thread's lock-free private
  `ts_gen0` list and promote to shared shards if the object becomes shared or
  during collection. The cycle collector stops the world for reachability,
  snapshot, and weakref detach; weakref callbacks, finalizers, and `tp_clear`
  run afterward with the world started. An automatic collection waits for the
  next eval-breaker check, so it never runs under a leaf lock or halfway
  through native code.
- **Eval-breaker checks.** `CHECK_EVAL_SIGNALS` polls on `RESUME`, backward
  jumps, and call returns. Long native loops (the regex engine, sort) poll
  too. Signal handlers run on the main thread.
- **Blocking calls.** `ALLOW_THREADS_BEGIN`/`END` and `BLOCKING_CALL` mark a
  thread detached around blocking syscalls and C calls so a stop-the-world
  request never waits on it.
- **Foreign threads and `fork`.** `ctypes` callbacks attach a C thread on
  entry. `rt_fork` stops the world around `fork()` so the child holds no leaf
  lock, then resets the child to single-threaded state.

## Errors return

Only opcode handlers (`src/opcodes/` and `src/eval.asm`) may jump into the
unwinder. Every other function records the exception and returns a failure
sentinel through its normal epilogue, so each native frame releases what it
owns. A function declares its sentinel on a `Fails:` docblock line, and lint
requires every caller to check it. [doc/asm-style.md](doc/asm-style.md#error-handling)
covers the macros.

Hot container mutators expose steal-on-success entry points (`*_steal*`): they
consume the caller's references on success and leave ownership with the caller
on failure.

### Type slot failure contracts

Lint cannot follow an indirect `call` through a type slot, so slot callers
rely on these contracts:

| Slot | Failure sentinel |
|------|------------------|
| `tp_call`, `tp_new`, `tp_repr`, `tp_str`, `tp_iter`, unary number slots, `nb_index`/`nb_int`/`nb_float`, `mp_subscript`, `sq_item` | `0` |
| `tp_getattr`, `tp_richcompare`, binary number slots, `sq_concat`/`sq_repeat`, `tp_iternext` | `0` **and** exception pending; `0` alone means absent, `NotImplemented`, or exhausted |
| `tp_hash`, `sq_length`, `mp_length`, `bf_getbuffer` | `-1` in all 64 bits of `rax`, and exception pending |
| `nb_bool`, `sq_contains`, `tp_setattr`, `mp_ass_subscript`, `sq_ass_item`, getset setter | `-1` and exception pending; callers sign-extend `eax` |
| `bf_releasebuffer`, `tp_dealloc`, `tp_traverse`, `tp_clear` | Cannot fail |

`op_call` turns a `0` return with nothing pending into `SystemError`.
`type_call` releases the half-built instance if `__new__` or `__init__` fails.

### Dict lookup contracts

| Entry | Use for | On failure |
|-------|---------|------------|
| `dict_get`, `dict_set`, `dict_get_index` | Any Python-reachable dict | Returns a sentinel; the caller must check |
| `dict_get_str`, `dict_set_str` | An exact `str` or immediate-int key into a runtime-owned dict | Cannot fail; `EXC_STRICT=1` traps if it does |
| `dict_get_mro` | A type namespace during MRO lookup | Reports absent and clears the error |
| `dict_get_quiet` | An attribute that is a C struct field in CPython | Reports absent and clears the error |

A `str` key alone does not qualify for the `_str` entries: a Python-reachable
dict may hold a foreign key with the same hash whose `__eq__` raises.

### Two exception fields

- `current_exception` is the exception in flight.
- `handled_exception` is the one an active `except` block is handling;
  `sys.exc_info()`, bare `raise`, and implicit `__context__` read it. Frame
  entry and exit swap it with the frame's saved state.

Ordinary code runs with `current_exception == 0`. Anything that runs Python
while an exception is pending (finalizers, weakref callbacks, trace hooks,
traceback printing) wraps the call in `exc_fetch`/`exc_restore`.

The native exception printer bounds the recursion of cause, context, and
exception-group traversal. At the limit it reports truncation and prints the
original exception and its traceback.

## Memory management

`src/alloc.asm` is a size-class pool allocator over one contiguous
reservation, with per-thread caches and a libc fallback for large blocks. A
block recycled through a free list is not a freed block, so memory checkers
need `APYTHON_MALLOC=libc`.

The reservation would count against `RLIMIT_AS`, so it is sized by that limit,
shrinks when `setrlimit` lowers it, and gives back what no pool has used when
libc has nothing left (`ap_span_give`).

`ap_malloc` does not fail. When libc refuses a block, a piece of a reserve is
unmapped to make room and `EB_NO_MEMORY` is set, which raises `MemoryError` at
the thread's next check of the eval breaker. The collector maps the reserve
again when it can; the process ends only if every piece is gone. The collector
itself uses the reserve for its tables without raising. A size that comes
from the running program (`bytes(n)`, `s.ljust(n)`, a length in a pickle, a
list that has doubled again) is therefore asked about first, with `mem_fits`
or `mem_fits_values`, which raise `MemoryError`. Asking costs nothing below
`MEM_ASK`. A function that grows a table returns the failure and leaves the
table as it was; a loop that appends to a list it is building checks each
append (`list_append_own`).

Reference counting frees most objects immediately. `src/gc.asm` is a
generational cycle collector for the rest. A type that sets
`TYPE_FLAG_HAVE_GC` must allocate every instance with `gc_alloc`, free with
`gc_dealloc`, and track it; a mixed type corrupts the heap, because
`gc_dealloc` backs up over the GC head. `gc_alloc` counts allocations, except
those a free list serves, and `gc_collect_auto` picks the generation by
CPython's rules; a full pass also waits until the long-lived objects have grown
by a quarter.

## Standard library and import

`stdlib/` is CPython's `Lib/`, vendored unmodified. `lib/` follows it on
`sys.path` and holds Python stand-ins for CPython's C modules, so nothing in
`lib/` can shadow a vendored module.

A stand-in ends with `_impcore._as_builtins(globals())`. Each function that
`src/builtins/doc.asm` lists for the module becomes a
`builtin_function_or_method` around the Python one. It then does not bind when
a class holds it, as `selectors` holds `select.select`, and its docstring,
signature and argument errors are CPython's. Tracebacks leave out the files
right in `lib/`, as CPython's have no entry for C.

A C-library module is usually split in two: a native core in `src/modules/`
(`_<name>core`) that owns syscalls, C ABIs, and hot loops, and a Python
surface in `lib/` that owns the object model, defaults, and error wording.
See [lib/README.md](lib/README.md).

Import runs CPython's own `importlib`. `src/import.asm` keeps a `sys.modules`
fast path and a bootstrap finder for the modules needed before `importlib`
exists. apython reads and writes `.pyc` files under its own `apython-312`
cache tag, so it never shares compiled bytecode with a CPython using the same
directories.

The program itself, whether a file, standard input, or `-c`, is compiled after
`site` has run, so its `SyntaxError` reaches a `sys.excepthook` that `site`
set, and its coding line may name a codec that `site` registered.

## Source compiler

`src/compiler/` compiles full Python 3.12 source to a `PyCodeObject`:

```text
  source --> lex --> parse (Pratt) --> AST --> symtab --> opt_fold
         --> codegen --> IR --> opt_ir --> assemble --> PyCodeObject
```

- **`op_meta` is the keystone.** Every instruction emission consults
  `op_meta` for cache padding, size, stack effect, and successors. It is
  generated from CPython 3.12's own `opcode` and `dis` modules, so stack
  effects are never guessed from a handler.
- **Errors are deferred.** Compiler passes run before any Python frame
  exists, so they never raise. They record the first error with
  `comp_error()` and return `0`; `compile.asm` installs the exception after
  freeing the arenas.
- **A refused source is parsed again, for its message.** The parser stops
  where it can go no further, which is seldom what CPython complains of.
  `synerr.asm` runs CPython's grammar with its rules for mistakes, from
  tables that `make regen` builds out of `synerr.gram`, and what it finds
  replaces the error. It never runs for a source that compiles, and the
  messages in `parse*.asm` stand only where it finds nothing.
- **Arenas, not refcounts.** AST nodes are fixed-size records addressed by
  index, and constants live in an object arena. `CompUnit.names` and
  `.consts` borrow from that arena; enter values through `comp_intern_cstr`
  or `comp_intern_keep`.

Compiler traps:

- **Pratt binding power.** The loop runs while `lbp > min_bp`, so a
  right-associative or lower-precedence operand passes `BP - 1`.
- **Node and object indices overlap.** A generic tree walker must exclude
  node kinds whose fields hold object indices (for example `AST_HANDLER`).
- **`ast_obj_at` returns a `Value`.** Immediate ints and floats live in the
  object arena; classify before reading `ob_type`.
- **Unbound labels** hold `-1`; `asm_check_labels` rejects them before
  resolution.
- **Early-exit cleanups.** Emit a `with` block's `__exit__` call on `return`,
  `break`, or `continue` under the enclosing handler's stamp, and pop
  enclosing loop iterators beneath the return value.

## Runtime invariants and traps

Lint does not enforce these.

- **Double encode or decode.** Never tail-jump from one packing function into
  another, or decode a result that is already a `Value`. The symptom is a
  value off by `2^48` or `V_INT_BIAS`, not a crash.
- **Marshal `FLAG_REF` order.** A container deserializer reserves its ref
  slot before reading children.
- **`func_call` assumes `r12` is the caller's frame.** A caller that
  overwrites `r12` restores it first.
- **Walk the MRO, not `tp_base`.** Under multiple inheritance use `MRO_NEXT`
  or `type_is_subtype`.
- **`object` defaults are not overrides.** `type_install_slots` skips them so
  a built-in subclass keeps its base's slots.
- **Inherited method tables are shared.** Call `slot_ensure_table` before
  patching a number, sequence, or mapping slot.
- **Test `TYPE_FLAG_METATYPE`.** Comparing `ob_type` against
  `user_type_metatype` misses custom metaclasses.
- **An empty `bases` tuple still anchors on `object`**, on every metaclass
  path.
- **Constructors live in `tp_new`.** `tp_call` on a type makes its instances
  callable.
- **A built-in slot needs a matching `tp_dict` entry.** The standard library
  inspects `hasattr(x, '__get__')` and `T.__str__ is object.__str__`. A
  wrapper thunk calls the defining type's slot, not the receiver's, or a
  subclass recurses forever.
- **Raw C fields in a heap type.** Instance dealloc and traverse walk every
  word from the dict slot to `tp_basicsize` as a `Value`. A type with raw
  native fields supplies its own `tp_traverse` and `tp_clear`.
- **Variable-size built-in subclasses.** `str` and `bytes` store their
  payload inline, so a subclass keeps its `__dict__` at the tail
  (`TP_DICT_AT_TAIL`).
- **Argument funnels.** Never pass a user argument to `int_to_i64`. Use
  `obj_as_index`, `obj_as_slice_index`, or `obj_is_true`. These run user
  code, so any length read before the call is stale after it.
- **A `tp_traverse` must preserve `r14`.** The collector keeps its visit
  callback there.
