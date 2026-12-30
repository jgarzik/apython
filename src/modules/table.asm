; table.asm - the built-in modules, in one place
;
; Single source of truth for modules compiled into the interpreter rather than
; found on sys.path, shared by imp_create_builtin_native (which instantiates
; each module lazily on first import) and sys.builtin_module_names (which os.py
; gates on via `if 'posix' in sys.builtin_module_names`).  Keeping both in one
; table ensures they stay in sync.
;
; A create_fn of 0 means import_init wires that module itself -- sys builds
; itself, and builtins wraps a dict that already exists -- while the name
; still belongs in sys.builtin_module_names.

%include "macros.inc"
%include "object.inc"


extern array_module_create
extern binascii_module_create
extern impcore_module_create
extern time_module_create
extern asyncio_module_create
extern native_asyncio_module_create
extern sre_module_create
extern abc_module_create
extern weakref_module_create
extern errno_module_create
extern posix_module_create
extern pwd_module_create
extern io_module_create
extern itertools_module_create
extern operator_module_create
extern posixshmem_module_create
extern gc_module_create
extern grp_module_create
extern cmath_module_create
extern math_module_create
extern random_module_create
extern mmap_module_create
extern multiprocessing_module_create
extern bisect_module_create
extern blake2_module_create
extern bz2_module_create
extern collectionscore_module_create
extern crypt_module_create
extern csv_module_create
extern ctypes_module_create
extern curses_module_create
extern curses_panel_module_create
extern datetime_module_create
extern dbm_module_create
extern elementtree_module_create
extern functools_module_create
extern gdbm_module_create
extern heapq_module_create
extern json_module_create
extern locale_module_create
extern lsprof_module_create
extern lzma_module_create
extern opcode_module_create
extern pickle_module_create
extern queue_module_create
extern contextvars_module_create
extern decimal_module_create
extern zoneinfo_module_create
extern unicodedata_module_create
extern socket_module_create
extern marshal_module_init
extern signal_module_create
extern spwd_module_create
extern zlib_module_create
extern hashlib_module_create
extern ssl_module_create
extern sqlite3_module_create
extern stat_module_create
extern statistics_module_create
extern struct_module_create
extern symtable_module_create
extern tokenize_module_create
extern posixsubprocess_module_create
extern syslog_module_create
extern pyexpat_module_create
extern thread_module_create
extern faulthandler_module_create
extern tracemalloc_module_create
extern testtracemalloc_module_create
extern uuid_module_create
extern warnings_module_create
extern readline_module_create
extern xxsubinterpreters_module_create
extern xxinterpchannels_module_create

section .rodata

bm_n_builtins: db "builtins", 0
bm_n_sys:      db "sys", 0
bm_n_syslog:   db "syslog", 0
bm_n_time:     db "time", 0
bm_n_asyncio_native: db "_asyncio_native", 0
bm_n_asyncio:  db "_asynciocore", 0
bm_n_sre:      db "_sre", 0
bm_n_sqlite3:  db "_sqlite3core", 0
bm_n_array:    db "array", 0
bm_n_binascii: db "binascii", 0
bm_n_abc:      db "_abc", 0
bm_n_errno:    db "errno", 0
bm_n_weakref:  db "_weakref", 0
bm_n_posix:    db "posix", 0
bm_n_pwd:      db "pwd", 0
bm_n_io:       db "_iocore", 0
bm_n_itertools: db "itertools", 0
bm_n_operator: db "_operator", 0
bm_n_posixshmem: db "_posixshmem", 0
bm_n_gc:       db "gc", 0
bm_n_grp:      db "grp", 0
bm_n_cmath:    db "cmath", 0
bm_n_math:     db "math", 0
bm_n_randomcore: db "_randomcore", 0
bm_n_mmapcore: db "_mmapcore", 0
bm_n_multiprocessing: db "_multiprocessing", 0
bm_n_bisect:   db "_bisect", 0
bm_n_bz2core: db "_bz2core", 0
bm_n_collectionscore: db "_collectionscore", 0
bm_n_crypt:   db "_crypt", 0
bm_n_csv:     db "_csv", 0
bm_n_ctypescore: db "_ctypescore", 0
bm_n_curses:  db "_curses", 0
bm_n_curses_panel: db "_curses_panel", 0
bm_n_datetime: db "_datetime", 0
bm_n_dbm:      db "_dbm", 0
bm_n_elementtree: db "_elementtree", 0
bm_n_faulthandler: db "_faulthandler", 0
bm_n_functools: db "_functools", 0
bm_n_gdbm:     db "_gdbm", 0
bm_n_heapq:    db "_heapq", 0
bm_n_json:     db "_json", 0
bm_n_locale:   db "_locale", 0
bm_n_lsprof:   db "_lsprof", 0
bm_n_lzmacore: db "_lzmacore", 0
bm_n_opcode:   db "_opcode", 0
bm_n_pickle: db "_pickle", 0
bm_n_queue:    db "_queue", 0
bm_n_contextvars: db "_contextvars", 0
bm_n_decimal: db "_decimal", 0
bm_n_zoneinfo: db "_zoneinfo", 0
bm_n_blake2:   db "_blake2", 0
bm_n_unicodedata: db "unicodedata", 0
bm_n_socket:   db "_socketcore", 0
bm_n_marshal:  db "marshal", 0
bm_n_signal:   db "_signalcore", 0
bm_n_spwd:     db "spwd", 0
bm_n_zlib:     db "_zlibcore", 0
bm_n_hashlib:  db "_hashlib", 0
bm_n_ssl:      db "_sslcore", 0
bm_n_stat:     db "_stat", 0
bm_n_statistics: db "_statistics", 0
bm_n_struct:     db "_struct", 0
bm_n_symtable: db "_symtable", 0
bm_n_tokenize: db "_tokenize", 0
bm_n_posixsubprocess: db "_posixsubprocess", 0
bm_n_impcore:  db "_impcore", 0
bm_n_pyexpat:  db "_pyexpatcore", 0
bm_n_thread:   db "_threadcore", 0
bm_n_tracemalloc: db "_tracemalloc", 0
bm_n_testtracemalloc: db "_testtracemalloc", 0
bm_n_uuid:     db "_uuid", 0
bm_n_warnings: db "_warnings", 0
bm_n_readline: db "readline", 0
bm_n_xxsubinterpreters: db "_xxsubinterpreters", 0
bm_n_xxinterpchannels: db "_xxinterpchannels", 0

align 8
global builtin_module_table
; Sorted by name, because sys.builtin_module_names is built straight from it
; and CPython's is sorted.  Nothing here depends on creation order; the two
; rows that would -- sys and builtins -- are wired before the loop runs.
builtin_module_table:
    dq bm_n_abc,      abc_module_create
    dq bm_n_asyncio_native, native_asyncio_module_create
    dq bm_n_asyncio,  asyncio_module_create
    dq bm_n_bisect,   bisect_module_create
    dq bm_n_bz2core,  bz2_module_create
    dq bm_n_collectionscore, collectionscore_module_create
    dq bm_n_crypt,    crypt_module_create
    dq bm_n_csv,      csv_module_create
    dq bm_n_ctypescore, ctypes_module_create
    dq bm_n_curses,   curses_module_create
    dq bm_n_curses_panel, curses_panel_module_create
    dq bm_n_datetime, datetime_module_create
    dq bm_n_dbm,      dbm_module_create
    dq bm_n_elementtree, elementtree_module_create
    dq bm_n_faulthandler, faulthandler_module_create
    dq bm_n_functools, functools_module_create
    dq bm_n_gdbm,     gdbm_module_create
    dq bm_n_hashlib,  hashlib_module_create
    dq bm_n_heapq,    heapq_module_create
    dq bm_n_impcore,  impcore_module_create
    dq bm_n_io,       io_module_create
    dq bm_n_itertools, itertools_module_create
    dq bm_n_operator, operator_module_create
    dq bm_n_json,     json_module_create
    dq bm_n_locale,   locale_module_create
    dq bm_n_lsprof,   lsprof_module_create
    dq bm_n_lzmacore, lzma_module_create
    dq bm_n_mmapcore, mmap_module_create
    dq bm_n_multiprocessing, multiprocessing_module_create
    dq bm_n_opcode,   opcode_module_create
    dq bm_n_pickle,   pickle_module_create
    dq bm_n_posixshmem, posixshmem_module_create
    dq bm_n_pyexpat,  pyexpat_module_create
    dq bm_n_queue,    queue_module_create
    dq bm_n_contextvars, contextvars_module_create
    dq bm_n_decimal, decimal_module_create
    dq bm_n_zoneinfo, zoneinfo_module_create
    dq bm_n_blake2,   blake2_module_create
    dq bm_n_randomcore, random_module_create
    dq bm_n_signal,   signal_module_create
    dq bm_n_socket,   socket_module_create
    dq bm_n_sqlite3,  sqlite3_module_create
    dq bm_n_sre,      sre_module_create
    dq bm_n_ssl,      ssl_module_create
    dq bm_n_stat,     stat_module_create
    dq bm_n_statistics, statistics_module_create
    dq bm_n_struct,   struct_module_create
    dq bm_n_symtable, symtable_module_create
    dq bm_n_testtracemalloc, testtracemalloc_module_create
    dq bm_n_thread,   thread_module_create
    dq bm_n_tokenize, tokenize_module_create
    dq bm_n_posixsubprocess, posixsubprocess_module_create
    dq bm_n_tracemalloc, tracemalloc_module_create
    dq bm_n_uuid,     uuid_module_create
    dq bm_n_warnings, warnings_module_create
    dq bm_n_weakref,  weakref_module_create
    dq bm_n_zlib,     zlib_module_create
    dq bm_n_array,    array_module_create
    dq bm_n_binascii, binascii_module_create
    dq bm_n_builtins, 0                 ; wraps builtins_dict_global
    dq bm_n_cmath,    cmath_module_create
    dq bm_n_errno,    errno_module_create
    dq bm_n_gc,       gc_module_create
    dq bm_n_grp,      grp_module_create
    dq bm_n_marshal,  marshal_module_init
    dq bm_n_math,     math_module_create
    dq bm_n_posix,    posix_module_create
    dq bm_n_pwd,      pwd_module_create
    dq bm_n_readline, readline_module_create
    dq bm_n_xxsubinterpreters, xxsubinterpreters_module_create
    dq bm_n_xxinterpchannels, xxinterpchannels_module_create
    dq bm_n_spwd,     spwd_module_create
    dq bm_n_sys,      0                 ; built by sys_module_init
    dq bm_n_syslog,   syslog_module_create
    dq bm_n_time,     time_module_create
    dq bm_n_unicodedata, unicodedata_module_create
bmt_end:

; Computed from the table size so adding or removing a row updates the count
; automatically.
align 8
global builtin_module_count
builtin_module_count:
    dq (bmt_end - builtin_module_table) / BuiltinModule_size

