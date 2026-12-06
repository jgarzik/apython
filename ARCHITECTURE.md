# Architecture

Internal architecture, runtime contracts, source layout, and non-obvious
invariants of **apython** (a Python 3.12 bytecode VM and source compiler in
x86-64 NASM assembly).

For assembly conventions, macro APIs, and `lint.py` rules, see
[STYLE.md](STYLE.md). For the 64-bit NaN-boxed `Value` encoding, see
[valuebox.md](valuebox.md). For build flags and dependencies, see
[README.md](README.md) and [Makefile](Makefile).

---

## Eval Loop & Execution Model

Callee-saved registers hold VM state across the direct-threaded bytecode
dispatch loop (`src/eval.asm`):

| Register | Role |
|----------|------|
| `rbx` | Bytecode IP (into `co_code[]`, already advanced past the 2-byte instruction word) |
| `r12` | Current frame (`PyFrame*`) |
| `r13` | Value stack top (`Value[]`, one 64-bit word per slot) |
| `r14` | State-1 cached TOS Value in `opcode_table_s1` (free callee-saved scratch in State-0 handlers) |
| `r15` | Current `ThreadState*` (pinned across eval loop; enforced by `check_handler_vm_regs`) |
| `ecx` | Opcode argument on handler entry |

Key design points:

- **2-state register-cached operand stack (`r14` / `opcode_table_s1`):**
  State 0 (`opcode_table`) keeps the full stack in memory `[stack_base..r13)`;
  State 1 (`opcode_table_s1`, `src/opcodes/stack_s1.asm`, `stack_s1_spec.asm`)
  keeps TOS live in `r14` (`DISPATCH_S1`) across hot loads, stores, unary/binary
  ops, compare-jumps, subscripts, and attribute ICs. Unhandled opcodes spill
  through a per-opcode `S1_SPILL` stub (a monomorphic jump via `opcode_table`); tracing toggles `opcode_dispatch_table_s1` to
  `opcode_trace_table_s1` (`eval_s1_hook_thunk`); cold deallocs, calls, and
  raises materialize `r14` with `PUBLISH_FRAME` first so GC, tracebacks, and
  unwinding always observe canonical State 0. Disable for A/B testing with
  `make NO_STACK_CACHE=1`.
- **`r15`-addressed hot state:** `co_names` and `co_consts` are cached in
  `ThreadState` (`LOAD_CO_NAMES reg`, `[r15 + ThreadState.eval_co_consts]`).
  Opcode handlers use `*_VM` refcount/publish macros via `r15` instead of
  half-rate `gs:` addressing; regular SysV functions keep the default `gs:`
  forms.
- **Lazy state publication:** `DISPATCH` does **not** store `PyFrame.disp_ip`
  or `disp_sp` on every bytecode. Pure-leaf handlers and specialized fast paths
  skip both stores, using `DECREF_V_LEAF` / `DECREF_OBJ_LEAF` so
  cold refcount-zero deallocs still publish `disp_ip = rbx - 2`.
  `eval_hook_thunk`, `CHECK_EVAL_SIGNALS`, and non-leaf handlers execute
  `PUBLISH_FRAME` before any `VPOP`, `call`, or `RAISE` (enforced statically by
  `check_lazy_publish` in `lint.py`). The unwinder reads `disp_ip`/`disp_sp`
  from the frame named by `ThreadState.eval_saved_r12`.
- **Hot/cold code layout:** the refcount macros keep only the owner and
  immortal paths inline; remote, sharded and dealloc arms live in
  `.text.unlikely` (`COLD_BEGIN`/`COLD_END`), so a handler's fast path is
  straight-line with no taken branch (`make NO_COLD_SPLIT=1` to compare).
  `src/eval.asm` and every `src/opcodes/*.asm` live in `.text.hot`, which
  `ld` gathers into one run, so the dispatch loop and the handlers share
  pages and iTLB entries instead of sitting a megabyte apart.
- **Hot global cache-line layout:** Read-mostly dispatch globals
  (`opcode_dispatch_table`, `opcode_dispatch_table_s1`, `eval_hook_mask`,
  `recursion_limit`, `builtins_dict_global`, `rt_threaded`) are co-located on
  one 64-byte cache line (`src/eval.asm`), while writable `eval_breaker` sits
  isolated on its own 64-byte line (`src/attach.asm`).
- **One-shot quickening & superinstructions:** On first execution of a code
  object (`op_resume`, when `eval_hook_mask == 0`, serialized under
  `ic_spec_lock` when `rt_threaded != 0` with `co_quickened = 1` published
  last), `code_quicken` fuses hot adjacent bytecode pairs (`214..218`, paired
  with runtime store fusions `219..221` and compare-jump fusions `210..213`).
  The second instruction stays intact so mid-pair jump targets remain valid,
  and `eval_hook_thunk` un-fuses all fused opcodes (`>= 210`) transparently
  whenever tracing is active.
- **PEP 669 monitoring (`src/monitoring.asm`):** `sys.monitoring` gates all
  17 events through `eval_hook_mask` bit 4 (`EVAL_HOOK_MONITOR = 16`), keeping
  disabled hot-path cost at zero. When enabled, `eval_hook_thunk` de-specializes
  hot call/iteration opcodes (`CALL_PY_EXACT_ARGS`, `CALL_BUILTIN_METHOD`,
  `FOR_ITER_*`) and dispatches step/lifecycle/jump/branch hooks, while per-code
  local masks and lazy `DISABLE` bitmaps live in `PyCodeObject.co_monitoring`
  (`PyCodeMonitoring`) with O(1) `restart_events()` generation invalidation.
- **Python 3.12 inline `CACHE` words** (2 bytes each, skipped by handlers):

| Opcode | CACHE entries | Skip bytes |
|--------|---------------|------------|
| `LOAD_ATTR` | 9 | 18 |
| `STORE_ATTR` | 4 | 8 |
| `CALL` | 3 | 6 |
| `BINARY_OP` | 1 | 2 |
| `COMPARE_OP` | 1 | 2 |

---

## Per-Thread State (`gs:ThreadState`)

Per-thread interpreter state — `current_exception`, `handled_exception`,
`eval_saved_r12`, `eval_base_rsp`, `*_pending` words, recursion counters, frame
data stack, repr/traceback cycle guards, trace hooks, asyncio loop, per-thread
allocator caches (`ts_sc_free`, `ts_sc_bump`, `ts_int_freelist`,
`ts_tuple_pool`, `ts_frame_pool`), per-thread UTF-8
cursor cache (`ts_str_cursor`), BRC merge queue (`ts_brc_*`), and
thread-local dict version clock (`ts_dict_ver`) — lives in `struc ThreadState`
(`src/include/threadstate.inc`), reached via `gs:` (`tstate_install` in
`src/eval.asm` points `gs` at `main_tstate` on startup).

Because `lea` ignores segment overrides, compute the linear address of a
`ThreadState` field via `TS_LEA reg, field` (or `[gs:ThreadState.ts_self]` +
offset); array fields can be indexed directly (`[gs:ThreadState.tb_seen +
rdx*8]`). A `gs:` access has roughly 2× load latency and half the store rate of
plain addressing, so use `gs:` on cold paths and load `ts_self` once (or use
pinned `r15` inside handlers).

---

## Free-Threaded Runtime (No GIL)

Threads are pthreads executing Python bytecode in parallel across CPU cores with
no GIL (`sys._is_gil_enabled() == False`). `src/sync.asm` holds the
synchronization core, `src/attach.asm` manages thread attachment, `eval_breaker`,
and fork safety, `src/modules/thread.asm` is `_threadcore`, `lib/_thread.py` is
the Python surface, and `src/shutdown.asm` runs `threading._shutdown()`,
`atexit` callbacks, and parks daemon threads at STW safepoints before
single-threaded teardown.

- **`rt_threaded` gate:** Global flag (`0` until a worker thread or foreign
  ctypes callback closure is active; un-latched back to `0` once all worker
  threads join and reset to `0` in a forked child). All leaf locks (`OBJ_LOCK`,
  `OBJ_LOCK2`, `RT_LOCK_GATED`) and `ALLOW_THREADS` / `BLOCKING_CALL`
  detach/reattach are single-branch no-ops while `rt_threaded == 0`, preserving
  single-threaded speed.
- **24-byte `PyObject` + Biased & Sharded Reference Counting (BRC):**
  `ob_ref_local` (+0, owner non-atomic RC), `ob_ref_shared` (+4, atomic RC
  `<< 2` + `REF_MERGED_BIT`/`REF_QUEUED_BIT`), `ob_tid` (+8, owner `ts_tid`;
  `0` = immortal, `0xFFFFFFFF` = merged, `0xFFFFFFFE` = `REF_TID_SHARDED`),
  `ob_mutex` (+12, direct 32-bit Linux futex), `ob_type` (+16). Owner
  `INCREF`/`DECREF` are non-atomic 32-bit inc/dec; remote decrements below zero
  enqueue onto the owner's `ts_brc_buf` via the 64-bucket `brc_buckets`
  registry (or merge directly if the owner exited). Shared callables and types
  promote to per-thread slotted refcount shards (`REF_TID_SHARDED`) to avoid
  atomic contention. Static singletons, static builtin methods/descriptors,
  module builtins, and interned strings are immortal (`ob_tid == 0`).
- **Strictly leaf object locks:** `OBJ_LOCK` / `OBJ_UNLOCK` guard mutable
  containers (`dict`, `set`, `list`, `bytearray`, `array`, `memoryview`, cells,
  user instances/types). Never hold a leaf lock across Python callbacks
  (`__eq__`, `__hash__`, `__repr__`, `__del__`, weakref callbacks), blocking
  syscalls, or any `DECREF` that may hit zero. All container, dunder, typecache,
  and weakref lookup paths return **owned** references.
- **Free-threaded inline caches & asymmetric RCU (`src/sync.asm`, `src/opcodes/load_ic.asm`):**
  All inline caches (`LOAD_GLOBAL_MODULE/BUILTIN` S0/S1, `LOAD_ATTR_METHOD_NO_DICT/WITH_VALUES`,
  `LOAD_ATTR_INSTANCE_VALUE` S0/S1, `LOAD_ATTR_PROPERTY`, `STORE_ATTR_INSTANCE_VALUE`,
  `STORE_ATTR_SLOT`) and `code_quicken` remain active when `rt_threaded != 0`
  (disable for A/B benchmarking with `make NO_THREADED_IC=1`). Cold installs
  serialize under `ic_spec_lock` (with pre-lookup `tp_version` verification and
  monotonic single-shot `CACHE` publication on attr/store sites). Lock-free MT
  readers (`LOAD_GLOBAL_*`, `LOAD_ATTR_METHOD_WITH_VALUES`, `LOAD_ATTR_PROPERTY`)
  bracket reads with `IC_READ_LOCK_VM`/`IC_READ_UNLOCK_VM` (a single thread-local
  store to `ThreadState.ts_ic_active` paired with Linux
  `SYS_membarrier(MEMBARRIER_CMD_PRIVATE_EXPEDITED)` in `ic_read_quiesce()`,
  with a 64-stripe futex fallback); rare mutators of `DICT_FLAG_IC_SHARED`
  dicts, `type_setattr`, and `__class__` reassignment call `ic_read_quiesce()`.
  Instance-dict ICs use leaf `OBJ_LOCK inst` -> `OBJ_LOCK plain_dict` order.
- **Stop-The-World (STW) safepoints & 8-shard GC:** `src/gc.asm` shards
  generation lists across 8 cache-line-padded shards (shard index in the low 3
  bits of `PyGC_Head.gc_next`). `gc_collect_gen` runs 2-phase STW
  (`stw_stop_world` / `stw_start_world`): exact BRC drain, reachability,
  snapshot, and weakref detach inside STW; weakref callbacks, PEP 442
  finalizers, and `tp_clear` run unlocked outside STW. While threaded, auto-GC
  in `gc_track` defers via `ts_gc_pending` + `EB_GC_COLLECT` so STW never runs
  under a leaf `OBJ_LOCK`.
- **Eval-breaker checkpoints (`CHECK_EVAL_SIGNALS`):** Polls global
  `eval_breaker` (`EB_STOP_WORLD`, `EB_SIGNAL`) and per-thread
  `ts_eval_breaker` (`EB_BRC_MERGE`, `EB_GC_COLLECT`) on `RESUME`, backward
  jumps, and call returns; `sre.asm` and `list_sort.asm` also poll
  `stw_requested`. Signals run on the main thread without stalling workers.
- **Blocking calls (`ALLOW_THREADS_BEGIN/END`, `BLOCKING_CALL`):** Mark the
  thread `TS_STATE_DETACHED` around blocking syscalls (`sleep`, `sem_wait`,
  `poll`, `io_uring_enter`, `socket`, `ssl`, `sqlite3`, `read`/`write`,
  `ffi_call`) so STW never waits on blocked threads.
- **Foreign C threads & `os.fork`:** `ctypes` `cx_tramp` guards callbacks with
  `rt_foreign_enter`/`rt_foreign_leave` via `pthread_getspecific(rt_tstate_key)`.
  `rt_fork` stops the world around `fork()` so no leaf futex is held in the
  child, resumes in the parent, and resets single-threaded state in the child.

Concurrency gates: `--selftest-sync`, `tests/test_thread_*.py`,
`make check-helgrind` (`HELGRIND=1`), `tests/run_thread_bench.sh`, and
`tests/reentry_probe.sh`.

---

## Error-Return & Runtime Contracts

Only opcode handlers (`src/opcodes/*.asm` and `src/eval.asm`) may jump into the
unwinder (`RAISE`, `raise_exception`, `ERR_*_JUMP`). Every called function
records the exception and returns through its normal epilogue so owned
references are released (see [STYLE.md](STYLE.md#error-handling-errors-return-protocol)
for `Fails:` docblocks, `ERR_*` macros, and `check_raise_wall`).
`python3 src/compiler/raisemap.py` maps handler jump targets,
`tests/raise_probe.sh` verifies error-path leak counts against
`tests/raise_leak_floor.txt`, and `tests/align_probe.py` walks the
disassembled CFG of every function, cold fragments included, to verify
SysV 16-byte `rsp` alignment at every call, with no floor (`;; ABI:
preserve` helpers are auto-discovered from `src/`; entry parity follows tail
jumps, so a helper a handler jumps to is checked at handler parity). Internal frameless (`;; ABI: leaf`) and
register-preserving (`;; ABI: preserve`) calling conventions are verified
statically by `check_abi_contracts` in `src/compiler/lint.py`. Hot container
mutators expose steal-on-success entry points (`list_append_steal`,
`dict_set_steal_v`, `dict_set_steal_kv`, `set_add_steal`) that consume owned
stack/iterator references on `0` and leave ownership with the caller on `-1`.

### Type Slot Failure Contracts

Lint cannot trace indirect `call reg` through type slots; every slot caller
relies on these contracts:

| Slot | Failure sentinel |
|------|------------------|
| `tp_call` (all builtin functions & methods), `tp_new` (`edx = 0` too), `tp_repr`, `tp_str`, `tp_iter`, unary number slots, `nb_index` / `nb_int` / `nb_float`, `mp_subscript`, `sq_item` | `0` |
| `tp_getattr`, `tp_richcompare`, binary number slots, `sq_concat` / `sq_repeat`, `tp_iternext` | `0` **and** exception pending (`0` alone = absent / `NotImplemented` / exhausted) |
| `tp_hash`, `sq_length`, `mp_length`, `bf_getbuffer` | `-1` in all 64 bits of `rax`, and exception pending |
| `nb_bool`, `sq_contains`, `tp_setattr`, `mp_ass_subscript`, `sq_ass_item`, getset setter | `-1` and exception pending (callers sign-extend `eax`) |
| `bf_releasebuffer`, `tp_dealloc`, `tp_traverse`, `tp_clear` | Cannot fail (`bf_releasebuffer` and `tp_dealloc` report errors as unraisable) |

`op_call` converts a `0` return with no pending exception into `SystemError`.
`type_call` releases the half-built instance if `__new__` or `__init__` returns `0`.

### Dict Lookup Contracts (`src/pyo/dict/*.asm`)

| Entry | Use for | Failure behavior |
|-------|---------|------------------|
| `dict_get` / `dict_set` / `dict_get_index` | Any Python-reachable dict (instance `__dict__`, globals, kwargs, `sys.modules`, arguments) | `Fails: 0?` / `-1` / `-1` (must check) |
| `dict_get_str` / `dict_set_str` | Exact `str` or int-immediate key into a runtime-owned dict (newly built, unpublished module table, internal registry) | Impossible (`EXC_STRICT=1` traps if hit) |
| `dict_get_mro` | Type namespace during MRO lookup | Returns absent, clears error (matches `_PyType_Lookup`) |
| `dict_get_quiet` | Reading an attribute that is a C struct field in CPython (e.g. `OSError.errno`) | Returns absent, clears error |

A `str` key alone does not qualify for `_str`: a Python-reachable dict may hold
a foreign key with the same hash whose `__eq__` raises. On hot miss-common paths
(attribute/global lookup), check `dict_get` / `dict_get_index` with
`ERR_DICT_GET` / `ERR_DICT_IDX` (inspects `rdx == -2` instead of loading `gs:`
on every miss).

### Two Exception Fields

- `current_exception` is the exception currently **in flight**.
- `handled_exception` is the exception an active `except` block is **handling**
  (`PUSH_EXC_INFO` installs it, `POP_EXCEPT` restores it; `sys.exc_info()`, bare
  `raise`, and implicit `__context__` read it). `eval_frame`/`eval_return` swap
  `handled_exception` with `PyFrame.exc_state` around each frame.
- Ordinary code executes with `current_exception == 0`. Anything invoking Python
  while an exception is pending (finalizers, weakref callbacks, trace hooks,
  traceback printing) wraps it with `exc_fetch` / `exc_restore`.

---

## Key Structs (`src/include/object.inc`)

All heap objects begin with the 24-byte `PyObject` header (`ob_ref_local` +0,
`ob_ref_shared` +4, `ob_tid` +8, `ob_mutex` +12, `ob_type` +16).

- **`PyTypeObject`**: `tp_call`, `tp_getattr`, `tp_setattr`, `tp_as_number`,
  `tp_as_sequence`, `tp_as_mapping`, `tp_base`, `tp_mro`, `tp_bases`,
  `tp_dictoffset`, `tp_version`, `tp_descr_get`, `tp_descr_set`.
- **`PyFrame`**: `code`, `globals`, `locals`, `stack_ptr`, `stack_base`,
  `disp_ip`, `disp_sp` (lazily published), `localsplus` (variable-size `Value[]`).
- **`PyIntObject`**: a read-only `mpz_t` view (`alloc` = 0, signed limb count
  `size`, limb pointer `d`) over sign-magnitude 64-bit `limbs`; immutable.
  See `valuebox.md`.
- **`DictEntry`** (24 bytes): `hash` +0, `key` +8, `value` +16. Occupied iff
  `key != 0`; empty iff `key == 0 && hash == 0`; tombstone iff
  `key == 0 && hash == -1`.
- **`PyCodeObject`**: `co_consts`, `co_names`, `co_firstlineno`, `co_linetable`,
  `co_code` (mutable inline bytecode buffer).
- **`PyStrObject`**: `ob_size` = byte length, `ob_length` = code-point length,
  `data` = NUL-terminated UTF-8. Equal for ASCII (the fast path). New strings
  must set both (`str_set_length` or direct arithmetic); `str_cp_offset` and
  `str_byte_to_cp` convert between byte and code-point indices.
- **`PyWeakRefObject`**: `wr_object` is a borrowed referent zeroed on death.
  Links live in a side table (`src/modules/weakrefmod.asm`) behind a lock-free
  2048-bucket presence filter consulted by `obj_dealloc` only when
  `weakref_live != 0`.

---

## Source Layout

No hand-written `.asm` file exceeds 128 KB (`check_file_size` in `lint.py`);
only generated tables may.

- **`src/main.asm`** — CLI parsing, startup sequence, `-t`/`--dis` modes.
- **`src/eval.asm`** — 256-entry bytecode jump table, exception unwinder,
  `raise_exception`, `eval_hook_thunk`, `code_quicken`.
- **`src/opcodes/*.asm`** — Opcode handlers by category (`load`, `load_ic`,
  `store`, `call`, `call_spec`, `build`, `build_spec`, `unpack`, `arith`,
  `arith_spec`, `flow`, `match`, `async`, `import`, `exc`, `raise`, `stack_s1`,
  `stack_s1_spec`).
- **`src/pyo/*.asm` and `src/pyo/{bytes,dict,exc,int,memoryview,sre,str}/*.asm`**
  — Core object types (`list`, `tuple`, `set`, `func`, `class`, `typeattr`,
  `instance_alloc`, `instance_attr`, `method`, `descriptors`, `descr_attr`,
  `iter`, `iter_reduce`, `singleton`, `slice`, `structseq`, `subclasses`,
  `super`, `code`, `frameobj`, `tracebackobj`, `generator`, `asyncgen`,
  `buffer`, `complex`, `float`, `fileobj`, `module`, `genericalias`,
  `uniontype`, plus multi-file subdirectories for `bytes/`, `dict/`, `exc/`,
  `int/`, `memoryview/`, `sre/`, and `str/`).
- **`src/methods/*.asm`** — Builtin type methods (`str`, `str_case`, `str_pred`,
  `str_parts`, `list`, `list_sort` timsort engine, `tuple`, `dict`, `set`,
  `num`, `bytes`, `bytes_str`, `bytearray_methods`, `descriptors`, `object`,
  `init` + `init_attrs` + `init_descr` + `init_iter` + `init_num` + `init_repr`).
  Basenames mirror `src/pyo/` intentionally (`methods/dict.asm` = dict methods;
  `pyo/dict/` = dict core).
- **`src/modules/*.asm`** — Native builtin modules and C-library shims (`abcmod`,
  `array*`, `asyncio_*`, `asyncmod`, `bisect`, `bz2`, `cmath`, `crypt`,
  `ctypes`, `curses*`, `dbm`, `elementtree*`, `errno`, `eventloop*`,
  `faulthandler`, `functools*`, `gc`, `gdbm`, `hashlib`, `heapq`, `impcore`,
  `io*`, `itertools`, `itertoolscore`, `json*`, `locale`, `lsprof`, `lzma`,
  `math*`, `mmap`, `multiprocessing`, `native_asyncio`, `opcode`, `picklebuf`,
  `posix*`, `pyexpat*`, `queue`, `random`, `readline`, `signal`, `socket*`,
  `spwd`, `sqlite3*`, `sre*`, `ssl`, `stat`, `statistics`, `symtable`,
  `syshooks`, `sysmod`, `thread`, `timemod`, `tracemalloc`, `ucd32*`,
  `unicodedata*`, `unicodenorm*`, `uuid`, `weakrefmod`, `zlib`). `table.asm` is
  the single registry for both `import_init` and `sys.builtin_module_names`.
  Several C-library shims use a split pattern (`_<name>core` in `src/modules/`
  behind a handle table + thin Python object surface in `lib/_<name>.py`):
  `_io`, `_socket`, `_zlib`, `_bz2`, `_lzma`, `_ctypes`, `_hashlib`, `_ssl`,
  `_thread`, `_typing`.
- **`src/builtins/*.asm` and `src/buildclass/*.asm`** — Builtin functions
  (`attr`, `builtins`, `compile`, `doc`, `exec`, `func`, `int`, `num`, `obj`,
  `pow`, `str`, `type`) and class construction (`buildclass`, `ns`, `stmt`,
  `type`).
- **`src/alloc.asm`** — Size-class pool allocator (`ap_malloc`/`ap_free`/
  `ap_realloc`) over one contiguous reservation, falling back to libc above
  512 B. `APYTHON_MALLOC=libc` disables pooling at runtime (required under
  valgrind); `NO_POOL=1` compiles it out; `POOL_TINY=1` shrinks the reservation
  to stress pool/libc crossover.
- **`src/import.asm`, `src/import_find.asm`, `src/marshal.asm`,
  `src/marshalw.asm`** — `sys.modules` fast path, bootstrap finder, and `.pyc`
  reader/writer (`apython-312` cache tag). Normal imports delegate to CPython's
  `importlib._bootstrap` via `lib/_importlib_bootstrap.py`.
- **`src/slots.asm`, `src/mro.asm`, `src/dunder.asm`, `src/format.asm`,
  `src/repr.asm`, `src/traceback.asm`, `src/excprint.asm`, `src/exc_format.asm`,
  `src/suggest.asm`, `src/frame.asm`, `src/object.asm`, `src/objerr.asm`,
  `src/gc.asm`, `src/sync.asm`, `src/attach.asm`, `src/shutdown.asm`,
  `src/systrace.asm`, `src/systrace_jump.asm`, `src/monitoring.asm`,
  `src/typecache.asm`, `src/val.asm`, `src/audit.asm`, `src/dtoa.asm`,
  `src/faultdump.asm`, `src/pathconfig.asm`, `src/runtime.asm`** — Core VM
  runtime subsystems.
- **`src/valtest.asm`, `src/alloctest.asm`, `src/synctest.asm`** — Built-in
  low-level selftests (`--selftest-value`, `--selftest-alloc`, `--selftest-sync`).
- **`stdlib/` and `lib/`** — `stdlib/` is unmodified CPython 3.12 `Lib/`
  (vendored by `tools/vendor_stdlib.sh`; tag in `stdlib/VENDORED`). `lib/` comes
  *after* `stdlib/` on `sys.path` and holds pure-Python stand-ins for CPython's
  C extension modules (see [lib/README.md](lib/README.md)).
- **`src/include/*.inc`** — Structs (`object.inc`, `threadstate.inc`, `io.inc`,
  `asyncio.inc`, `posix.inc`, `pyexpat.inc`, `sqlite3.inc`), macros
  (`macros.inc`, `value.inc`, `sync.inc`, `attach.inc`, `helgrind.inc`,
  `ic_guards.inc`, `opcodes.inc`, `methodinit.inc`, `builtins_types.inc`), and
  private ABIs (`posixpath.inc`, `sre.inc`, `eventloop.inc`, `listsort.inc`,
  `marshal.inc`).

---

## Source Compiler (`src/compiler/`)

Compiles full Python 3.12 source (`match`, `except*`, PEP 701 f-strings, async,
PEP 709 sync comprehensions, PEP 695 type parameters) into `PyCodeObject`.

| File | Role |
|------|------|
| `compiler.inc` | Token/AST kinds, binding powers, `Buf`/`Comp`/`CompUnit`/`Instr` |
| `tables.asm` *(generated)* | Char classes, keywords, operators, `op_meta` opcode metadata (`gen_tables.py`) |
| `prule.asm` *(generated)* | Pratt precedence grammar table (`gen_prule.py`) |
| `lex.asm` | Tokenizer (indentation, operators, names, numbers, strings) |
| `ast.asm` | 32-byte AST nodes in a `Buf` (u32 indices) + bump `Arena` |
| `parse.asm`, `parse_str.asm`, `parse_stmt.asm`, `parse_try.asm`, `pattern.asm`, `fstring.asm`, `fstrscan.asm` | Pratt expressions, string literals/escapes/`\N{...}`, statements, `try`/`with`, `match` patterns, PEP 701 f-string scanner |
| `symtab.asm` | Scopes, local/cell/free classification, name mangling |
| `codegen.asm` (+ `_stmt`, `_func`, `_try`, `_comp`, `_match`, `_generic`), `unparse.asm` | AST → bytecode IR (PEP 709 sync comprehension inlining, PEP 695 generics) and PEP 563 annotation expression unparsing |
| `opt_fold.asm` | AST constant folding (unary/binary/tuple/list/set/slice literals) |
| `opt_ir.asm` | IR peephole, jump threading, DCE, `LOAD_FAST_CHECK` definite-assignment pass (`opt_locals`) |
| `assemble.asm` | `EXTENDED_ARG` fixpoint, stack depth, exception table, line table |
| `compile.asm`, `comperr.asm` | Pipeline driver, `compile()`/`exec()`/`eval()`, deferred error/warning reporting |
| `unicodename.asm`, `unicodecase.asm` *(generated)*, `uniname.asm` | Front-coded `\N{...}` names and Unicode case/flag tables (`gen_unicodename.py`, `gen_unicodecase.py`; `gen_unicodenorm.py` / `gen_ucd32.py` generate `src/modules/` tables) |
| `dis.asm`, `comptest.asm`, `lint.py` | `--dis`, `--selftest-compile`, static assembly linter |

Key compiler design rules:

- **`op_meta` is the keystone:** Every instruction emission routes through
  `op_meta` (CACHE padding, sizing, stack effect, successors), generated from
  CPython 3.12's own `opcode`/`dis` via `make regen`. Generated tables are
  committed so building never requires Python (`make clean` leaves them alone).
- **Never call `raise_exception`, `SET_EXC`, or `FAIL` from compiler passes.**
  `./apython foo.py` compiles before any Python frame exists. Record errors via
  `comp_error()` and return `0`; `compile.asm` installs the exception after
  freeing all arenas.

### Compiler Traps

- **Pratt binding power off-by-one:** The loop runs while `lbp > min_bp`, so
  right-associative or lower-precedence operands (ternary `else`, lambda body)
  must pass `BP - 1`, not `BP`.
- **Node vs. object index-space collisions:** AST node indices and object arena
  indices overlap. Generic tree walkers (`sym_visit`, `cg_has_annotation`) must
  exclude node kinds whose `a`/`b`/`c` hold object indices (e.g., `AST_HANDLER`).
  Also note `for/else` stores its `else` block in `clist` with `nchild == 0`.
- **CPython stack effects:** Take stack effects from CPython's `opcode`/`dis`
  (`op_meta`), not from guessing a handler's pops (e.g., `MATCH_KEYS` pops
  neither subject nor keys).
- **Unbound jump labels:** Unbound labels hold `-1`; `asm_check_labels` rejects
  them before resolution.
- **Borrowed pointers in `CompUnit.names`/`.consts`:** Both hold borrowed refs
  owned by the object arena — always enter via `comp_intern_cstr` /
  `comp_intern_keep`.
- **Early-exit cleanup region stamping:** Emit `with` `__exit__` cleanups on
  `return`/`break`/`continue` under the *enclosing* exception handler stamp (not
  the `with` block's own), and pop enclosing loop iterators beneath the return
  value.

---

## Runtime Invariants & Subtle Traps

Non-lint-enforced traps that recur in this codebase:

- **Marshal `FLAG_REF` ordering:** Container deserializers must reserve their
  ref slot *before* reading children (`r_ref_reserve` / `r_ref_insert` in
  `src/marshal.asm`).
- **`func_call` assumes `r12` = caller frame:** Callers like `type_call` that
  overwrite `r12` must restore it before invoking `func_call`.
- **Double encode/decode:** Never tail-`jmp` from a packing function into
  another packing function, or decode a result already returned as a `Value`
  (shows up as values off by `2^48` or `V_INT_BIAS`, not a crash).
- **Shadowing a builtin base's slot:** `object` defaults are not user overrides;
  `type_install_slots` skips them (`slot_is_object_default`) so builtin
  subclasses keep their base's slots.
- **Walk the MRO, not `tp_base`:** Under multiple inheritance, always use
  `MRO_NEXT walker, origin` or `type_is_subtype` (handles static types with no
  `tp_mro` via `tp_base` automatically).
- **Copy-on-write for inherited method tables:** `type_from_parts` shares the
  base's `tp_as_number`/`tp_as_sequence`/`tp_as_mapping` pointer; always call
  `slot_ensure_table` before patching a slot.
- **Variable-size builtin subclasses:** `str` and `bytes` store payload inline
  and use `TP_DICT_AT_TAIL` (and negative `md_offset` / `tp_tailslots` for `str`
  slots); `bytearray` and `memoryview` have no `__dict__` but still require
  `tp_basicsize` set.
- **Class check via `TYPE_FLAG_METATYPE`:** Never compare `ob_type ==
  user_type_metatype` (misses custom metaclasses); test `TYPE_FLAG_METATYPE`.
- **Empty `bases` tuple != no bases:** `type(name, (), ns)` must anchor on
  `object` on every metaclass path, or the MRO lacks `object`.
- **Builtin slots need matching `tp_dict` entries:** Stdlib inspects
  `hasattr(x, '__get__')`, `T.__str__ is object.__str__`, etc. Any wrapper thunk
  must call the *defining* type's slot (not the receiver's) to avoid subclass
  infinite recursion.
- **Constructors live in `tp_new`, not `tp_call`:** `tp_call` on a type makes
  its *instances* callable; constructing the type goes through `tp_new` via
  `type_call`.
- **`ast_obj_at` returns a `Value`, not a guaranteed pointer:** Immediate ints
  and floats live in the object arena; classify before reading `ob_type`.
- **Raw C fields inside a heaptype:** `instance_dealloc`/`instance_traverse`
  walk every word from dict slot to `tp_basicsize` as `Value`s. Types with raw
  native fields (`_io.FileIO`, `_io.BytesIO`) must supply their own
  `tp_traverse`/`tp_clear` and zero raw fields before delegating dealloc.
- **Index and boolean argument funnels:** Never pass arbitrary user arguments to
  `int_to_i64`; use `obj_as_index` (indices), `obj_as_slice_index` (slice
  bounds), or `obj_is_true` (truthiness).
- **`TYPE_FLAG_HAVE_GC` covers every allocation site:** Once set on a type,
  *every* constructor must use `gc_alloc` and *every* free must use `gc_dealloc`
  (because `gc_dealloc` backs up by `GC_HEAD_SIZE`), and instances must be
  tracked so cycles are collectable.

---

## Testing Oracles & Ratchets

- **Adding tests:** Create `tests/test_<feature>.py`; `make check` auto-discovers
  it. Tests listed in `tests/known_failures.txt` are expected XFAIL and fail the
  run once they pass (remove the entry in the commit that fixes it).
- **`make check-source` vs. `make check-cpython-source`:** Both hand `.py`
  source directly to apython's compiler (reaching paths CPython's `.pyc` folder
  hides). `check-source` diffs output against system `python3`;
  `check-cpython-source` diffs against the **same file run from its `.pyc`**
  under `./apython` (because `tests/cpython/` drives our own `unittest` and
  `lib/test/`). Neither compares bytecode directly; only observable behavior is
  compared, minus a documented narrow band of legitimate compiler choices
  (folded-constant identity, code introspection, compile-time wording — see the
  probe script headers).
- **Floor ratchets:** `tests/stdlib_floor.txt`, `tests/raise_leak_floor.txt`,
  `tests/compile_floor.txt`, and `tests/cpython_source_floor.txt` prevent
  regressions. Raise a floor in the commit that earns it using `--record` on the
  corresponding script (`tests/stdlib_probe.sh`, `tests/source_probe.sh`,
  `tests/cpython_source_probe.sh`).
