# Makefile for apython - Python bytecode interpreter in x86-64 assembly

VERSION_MAJOR = 0
VERSION_MINOR = 9
VERSION_PATCH = 2
VERSION = $(VERSION_MAJOR).$(VERSION_MINOR).$(VERSION_PATCH)

NASM = nasm
# -w+all: every NASM warning, and -w+error makes each one fatal.
# -w-unknown-warning: NASM 2.16.01's own standard macros name warning
# classes it does not know, once per `alignb`; that noise is not ours.
# label-redef stays non-fatal (2.16.01 misfires on repeated `extern` lines
# inside macro expansions).
# -w-reloc: NASM 3.x (CI's) flags every reference to another section, both
# RIP-relative (`lea rcx, [rel some_bss]`) and absolute (`dq some_func`); in
# ELF those are ordinary PC32/ABS64 relocations the linker resolves, and
# binary_probe already rejects the one harmful outcome, a TEXTREL.
NASMFLAGS = -f elf64 -I src/include/ -I src/compiler/ -g -F dwarf \
    -w+all -w-unknown-warning -w-reloc -w+error \
    -w-error=label-redef \
    -DVERSION_MAJOR=$(VERSION_MAJOR) -DVERSION_MINOR=$(VERSION_MINOR) \
    -DVERSION_PATCH=$(VERSION_PATCH) -DVERSION_STR=\"$(VERSION)\"
VARIANT_PARTS :=
# INT_STRESS=N boxes every |int| >= N as a heap PyIntObject, so the normal
# test suite exercises the heap-int paths.  Use it to shake out code that only
# handles SmallInt operands.  INT_STRESS=1 defaults the threshold to 8.
ifdef INT_STRESS
ifeq ($(INT_STRESS),1)
INT_STRESS_THRESHOLD = 8
else
INT_STRESS_THRESHOLD = $(INT_STRESS)
endif
NASMFLAGS += -DINT_STRESS_BOX=$(INT_STRESS_THRESHOLD)
VARIANT_PARTS += int-stress-$(INT_STRESS_THRESHOLD)
endif

# FLOAT_STRESS=1 makes every float a heap PyFloatObject, as only a NaN is
# otherwise, so the normal suite finds code that forgets to release a float or
# takes one to be an immediate.
ifdef FLOAT_STRESS
NASMFLAGS += -DFLOAT_STRESS
VARIANT_PARTS += float-stress
endif

# NO_INT_FREELIST=1 sends every heap integer back to libc instead of onto
# int.asm's free list.  Do this when running under valgrind: a recycled block
# is not a freed one, so a use-after-free on an integer is invisible while the
# list is on.  It costs about 20% on loops whose accumulator has outgrown the
# immediate range, and nothing on anything else.
ifdef NO_INT_FREELIST
NASMFLAGS += -DNO_INT_FREELIST
VARIANT_PARTS += no-int-freelist
endif

# EXC_STRICT=1 makes the interpreter trap (ud2) when an instruction ends, or
# a frame is entered from C, with an exception still pending.  Ordinary code
# runs with nothing pending -- ERR_PENDING and ERR_M1 depend on it -- and a
# stale one is otherwise silent until something misreads it.  Run the suite
# under it after touching anything that sets or clears an exception.
ifdef EXC_STRICT
NASMFLAGS += -DEXC_STRICT
VARIANT_PARTS += exc-strict
endif

# NO_POOL=1 compiles the pool allocator out of src/alloc.asm, leaving the thin
# libc wrappers ap_malloc/ap_free/ap_realloc used to be.  APYTHON_MALLOC=libc
# does the same at run time, without a rebuild, and that is the one to reach
# for under valgrind: a block recycled through a size-class free list is not a
# freed block, so every use-after-free in the interpreter goes invisible while
# the pools are on.  Reach for BOTH it and NO_INT_FREELIST=1 there.
ifdef NO_POOL
NASMFLAGS += -DNO_POOL
VARIANT_PARTS += no-pool
endif

# POOL_TINY=1 shrinks the reservation from a gigabyte to a megabyte, so an
# ordinary program EXHAUSTS it and every later allocation falls through to
# libc -- which turns the whole existing corpus into a test of the crossover,
# where pool pointers and libc pointers are live at the same time and each has
# to be freed by the right one.
ifdef POOL_TINY
NASMFLAGS += -DAP_SPAN_TINY
VARIANT_PARTS += pool-tiny
endif

# NO_COLD_SPLIT=1 keeps the refcount macros' rare arms (remote, sharded,
# dealloc call) inline instead of in .text.unlikely, for A/B measurement of
# the hot/cold code layout.
ifdef NO_COLD_SPLIT
NASMFLAGS += -DNO_COLD_SPLIT
VARIANT_PARTS += no-cold-split
endif

# NO_STACK_CACHE=1 disables the 1-slot register-cached operand stack (r14 /
# State-1 dispatch table), materializing TOS onto the memory stack at every
# DISPATCH_S1 for clean A/B benchmarking and regression isolation.
ifdef NO_STACK_CACHE
NASMFLAGS += -DNO_STACK_CACHE
VARIANT_PARTS += no-stack-cache
endif

# NO_THREADED_IC=1 disables free-threaded inline caches and quickening (reverts
# to deopting/skipping ICs when rt_threaded != 0) for clean MT A/B benchmarking.
ifdef NO_THREADED_IC
NASMFLAGS += -DNO_THREADED_IC
VARIANT_PARTS += no-threaded-ic
endif

# HELGRIND=1 compiles Valgrind Helgrind client-request annotations into
# src/sync.asm so `valgrind --tool=helgrind` understands custom futex locks,
# STW barriers, and BRC handoffs, and uses striped IC reader locks instead of
# asymmetric SYS_membarrier RCU.  Zero cost when unset.
ifdef HELGRIND
NASMFLAGS += -DHELGRIND
VARIANT_PARTS += helgrind
endif

EMPTY :=
SPACE := $(EMPTY) $(EMPTY)
ifeq ($(strip $(VARIANT_PARTS)),)
VARIANT := default
TARGET := apython
else
VARIANT := $(subst $(SPACE),-,$(strip $(VARIANT_PARTS)))
TARGET := apython-$(VARIANT)
endif
OBJDIR := build/$(VARIANT)

CC = cc
# -lm is for complex: hypot, pow, atan2, exp, log, cos and sin, which
# src/pyo/complex.asm calls for the general complex power and for abs().
# float.asm avoids libm by doing its own x87 sequence; complex does not, since
# the polar form needs all seven and hand-rolling them would be a worse bargain.
# -z noexecstack: the process stack is never executable, whatever an
# object's notes say (tests/binary_probe.py checks every object has one).
# -z relro -z now: Full RELRO so the GOT is read-only after startup.
# --fatal-warnings: a link warning (an executable-stack note, a common
# symbol, a missing note) fails the build instead of scrolling past.
# EXPAT_DIR: prefix of a libexpat >= 2.7.2 (the AllocTracker setters need
# it; the system 2.6.1 does not export them).  Empty = system libexpat.
EXPAT_DIR ?=
comma := ,
EXPAT_LDFLAGS = $(if $(EXPAT_DIR),-L$(EXPAT_DIR)/lib -Wl$(comma)-rpath$(comma)$(EXPAT_DIR)/lib)
LDFLAGS = -no-pie -Wl,-z,noexecstack -Wl,-z,relro,-z,now -Wl,--fatal-warnings $(EXPAT_LDFLAGS) -lc -lm -lgmp -lz -lssl -lcrypto -lexpat -lbz2 -llzma -lffi -lsqlite3 -lgdbm_compat -lgdbm -luuid -lcrypt -lpanelw -lncursesw -ldl -lpthread

# Source files.  Everything the interpreter is built from lives under src/:
# the eval loop and runtime at the top, then objects, methods and opcode
# handlers, and the Python source compiler in its own subdirectory.
SRCS = $(wildcard src/*.asm) $(wildcard src/*/*.asm) $(wildcard src/*/*/*.asm)
# Objects mirror the source tree under build/$(VARIANT)/.
OBJS = $(SRCS:src/%.asm=$(OBJDIR)/%.o)
# libmpdec, the arithmetic under src/modules/decimal*.asm, is CPython's copy
# unchanged (tools/vendor_libmpdec.sh) and is linked in.  mpdecimal.h wants a
# pyconfig.h to exist; vendor/include has one.
MPDEC_OBJS = $(patsubst vendor/%.c,$(OBJDIR)/vendor/%.o,$(wildcard vendor/libmpdec/*.c))
OBJS += $(MPDEC_OBJS)
MPDEC_CFLAGS = -O2 -DCONFIG_64=1 -DASM=1 -Ivendor/include -Ivendor/libmpdec
HEADERS = $(wildcard src/include/*.inc) $(wildcard src/compiler/*.inc)

# Flag stamp per variant directory so NASMFLAGS changes still trigger rebuilds.
FLAGSTAMP = $(OBJDIR)/.flags
$(shell mkdir -p $(OBJDIR); printf '%s\n' '$(NASMFLAGS)' | cmp -s - $(FLAGSTAMP) \
    || printf '%s\n' '$(NASMFLAGS)' > $(FLAGSTAMP))

PYTHON ?= python3

# Per-object %include dependency map (generated in ~20ms; falls back to all
# HEADERS if Python is unavailable on a clean build host).
DEPSFILE = $(OBJDIR)/.deps.mk
HAS_DEPS := $(shell command -v $(PYTHON) >/dev/null 2>&1 \
    && $(PYTHON) src/compiler/gen_deps.py $(OBJDIR) $(DEPSFILE) $(SRCS) \
    && echo 1 || echo 0)
ifeq ($(HAS_DEPS),1)
FALLBACK_HEADERS =
else
FALLBACK_HEADERS = $(HEADERS)
endif

# (PYTHON defined above for dependency generation)

.PHONY: all install uninstall clean regen check check-reentry check-raise gen-cpython-tests check-cpython check-cpython-source check-stdlib check-pkg rc-sweep rc-sweep-control conformance check-re check-source check-pyc check-arity check-syntax check-dtoa check-round check-helgrind check-memcheck lib-pyc

all: $(TARGET) lib-pyc build/_ctypes_test.so

.PHONY: package
package:
	tools/package $(VERSION)

# The C library CPython's ctypes tests call into: Modules/_ctypes/_ctypes_test.c
# verbatim, over a stand-in <Python.h> (tests/ctypes/Python.h), because the
# tests reach it through CDLL(_ctypes_test.__file__) and never as an extension.
# lib/_ctypes_test.py points __file__ here.
build/_ctypes_test.so: tests/ctypes/_ctypes_test.c tests/ctypes/_ctypes_test.h tests/ctypes/Python.h
	@mkdir -p build
	$(CC) -shared -fPIC -O1 -w -I tests/ctypes -o $@ tests/ctypes/_ctypes_test.c -lm

# Regenerate the machine-written assembly.  Deliberately phony and deliberately
# not a prerequisite of anything: the outputs are committed so that building
# apython never needs Python, and gen_tables.py refuses to run on anything but
# CPython 3.12, so a real file rule would break the build for everyone else the
# moment a fresh clone's mtimes came out in the wrong order.
regen:
	$(PYTHON) src/compiler/gen_tables.py > src/compiler/tables.asm.new
	mv src/compiler/tables.asm.new src/compiler/tables.asm
	$(PYTHON) src/compiler/gen_prule.py
	$(PYTHON) src/compiler/gen_synerr.py > src/compiler/synerr_tables.asm.new
	mv src/compiler/synerr_tables.asm.new src/compiler/synerr_tables.asm
	$(PYTHON) src/compiler/gen_unicodename.py > src/compiler/unicodename.asm.new
	mv src/compiler/unicodename.asm.new src/compiler/unicodename.asm
	$(PYTHON) src/compiler/gen_unicodecase.py > src/compiler/unicodecase.asm.new
	mv src/compiler/unicodecase.asm.new src/compiler/unicodecase.asm
	$(PYTHON) src/compiler/gen_unicodedata.py > src/modules/unicodedataprops.asm.new
	mv src/modules/unicodedataprops.asm.new src/modules/unicodedataprops.asm
	$(PYTHON) src/compiler/gen_unicodenorm.py > src/modules/unicodenorm_tables.asm.new
	mv src/modules/unicodenorm_tables.asm.new src/modules/unicodenorm_tables.asm
	$(PYTHON) src/compiler/gen_ucd32.py > src/modules/ucd32_tables.asm.new
	mv src/modules/ucd32_tables.asm.new src/modules/ucd32_tables.asm
	$(PYTHON) src/compiler/gen_ast.py > lib/_ast.py.new
	mv lib/_ast.py.new lib/_ast.py
	$(PYTHON) src/compiler/gen_builtins_doc.py > src/builtins/doc.asm.new
	mv src/builtins/doc.asm.new src/builtins/doc.asm
	$(PYTHON) src/compiler/gen_stdlib_names.py > src/stdlib_names.asm.new
	mv src/stdlib_names.asm.new src/stdlib_names.asm
	$(PYTHON) src/compiler/gen_frozen.py > src/modules/frozen_tables.asm.new
	mv src/modules/frozen_tables.asm.new src/modules/frozen_tables.asm
	$(PYTHON) src/gen_dtoa.py

$(TARGET): $(OBJS)
	$(CC) -o $@ $^ $(LDFLAGS)

# The library is byte-compiled by apython itself, under its own apython-312
# cache tag: importlib reads only sys.implementation.cache_tag, so a
# CPython-compiled .pyc would never be used, and a CPython sharing these
# directories never runs bytecode apython compiled.  Absolute paths, so the
# co_filename every traceback prints is where the file is even for the
# modules loaded before importlib is there to fix it up.  The whole of
# stdlib/ takes well under a second.
lib-pyc: $(TARGET)
	@./$(TARGET) -m compileall -q $(CURDIR)/stdlib $(CURDIR)/lib >/dev/null 2>&1 || true

# An installation in CPython's own layout, so that site.py, sysconfig, venv
# and pip -- each of which builds paths from these names -- find everything
# where they look:
#
#   $(PREFIX)/bin/apython
#   $(PREFIX)/lib/python3.12/              stdlib/, CPython's Lib/
#   $(PREFIX)/lib/python3.12/lib-dynload/  lib/, the stand-ins for C modules
#   $(PREFIX)/lib/python3.12/site-packages/
#
# The default prefix is a directory of its own rather than /usr/local, where
# lib/python3.12 may already be a real CPython's.  src/pathconfig.asm is the
# other half of this: it recognises the layout from the binary's location.
PREFIX ?= /usr/local/apython
INSTLIB = $(DESTDIR)$(PREFIX)/lib/python3.12

install: all
	install -d $(DESTDIR)$(PREFIX)/bin $(INSTLIB)/lib-dynload $(INSTLIB)/site-packages
	install -m 755 $(TARGET) $(DESTDIR)$(PREFIX)/bin/apython
	cd stdlib && find . -name __pycache__ -prune -o -type f -print \
	    | cpio -pdm --quiet $(INSTLIB)
	cd lib && find . -path ./test -prune -o -name __pycache__ -prune \
	    -o -name README.md -o -name LICENSE.python -o -name _ctypes_test.py \
	    -o -type f -print \
	    | cpio -pdm --quiet $(INSTLIB)/lib-dynload
	./$(TARGET) -m compileall -q -d $(PREFIX)/lib/python3.12 $(INSTLIB)

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/apython
	rm -rf $(INSTLIB)
	rmdir -p $(DESTDIR)$(PREFIX)/bin $(DESTDIR)$(PREFIX)/lib 2>/dev/null || true

# One rule for every source directory; per-object header dependencies come from
# $(DEPSFILE) (generated by src/compiler/gen_deps.py) so header edits rebuild
# only the units that actually %include them.
$(OBJDIR)/%.o: src/%.asm $(FALLBACK_HEADERS) $(FLAGSTAMP)
	@mkdir -p $(@D)
	$(NASM) $(NASMFLAGS) -o $@ $<

$(OBJDIR)/vendor/%.o: vendor/%.c $(wildcard vendor/libmpdec/*.h) vendor/include/pyconfig.h
	@mkdir -p $(@D)
	$(CC) $(MPDEC_CFLAGS) -c -o $@ $<

ifeq ($(HAS_DEPS),1)
include $(DEPSFILE)
endif

# The generated tables.asm and unicodename.asm under src/compiler are checked-in
# sources, not build products -- see `regen` below.  clean must never touch them.
clean:
	rm -rf build apython apython-*
	find lib stdlib tests -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true

# Test target: compile .py to .pyc, run both python3 and apython, diff
check: $(TARGET) lib-pyc
	@APYTHON=./$(TARGET) bash tests/run_tests.sh
	@APYTHON=./$(TARGET) $(PYTHON) tests/align_probe.py
	@APYTHON=./$(TARGET) APYTHON_OBJDIR=$(OBJDIR) $(PYTHON) tests/binary_probe.py
	@$(PYTHON) tests/lint_selftest.py
	@$(PYTHON) tests/conformance_test.py
	@APYTHON=./$(TARGET) bash tests/pyc_probe.sh
	@APYTHON=./$(TARGET) bash tests/arity_probe.sh
	@APYTHON=./$(TARGET) $(PYTHON) tests/kwargs_probe.py
	@APYTHON=./$(TARGET) bash tests/typefuzz_probe.sh
	@APYTHON=./$(TARGET) bash tests/reentry_probe.sh
	@APYTHON=./$(TARGET) bash tests/raise_probe.sh
	@APYTHON=./$(TARGET) bash tests/syntax_probe.sh

# A malformed .pyc has to be refused rather than run.  Not a tests/test_*.py:
# the point is what happens when the interpreter is HANDED a file, which a
# program running inside one cannot ask.
check-pyc: $(TARGET)
	@APYTHON=./$(TARGET) bash tests/pyc_probe.sh

# Every method of every builtin type, called with 0..3 arguments and compared
# against CPython on whether the call was refused.  Ratchets against
# tests/arity_floor.txt.
check-arity: $(TARGET)
	@APYTHON=./$(TARGET) bash tests/arity_probe.sh
	@APYTHON=./$(TARGET) bash tests/typefuzz_probe.sh

# Each container operation with Python running in the middle of it and
# changing the container.  A wall: nothing may crash.  `--valgrind` runs the
# same corpus under valgrind, which takes minutes.
check-reentry: $(TARGET)
	@APYTHON=./$(TARGET) bash tests/reentry_probe.sh

# Every builtin made to FAIL, with the allocator's live-block count read
# around each failure.  Ratchets against tests/raise_leak_floor.txt, in both
# directions.
check-raise: $(TARGET)
	@APYTHON=./$(TARGET) bash tests/raise_probe.sh

# A syntax error's message and its five location fields, against CPython's,
# over tests/syntax_corpus.txt.  Ratchets against tests/syntax_floor.txt;
# `bash tests/syntax_probe.sh --show` prints what still differs.
check-syntax: $(TARGET)
	@APYTHON=./$(TARGET) bash tests/syntax_probe.sh

# Run the whole test corpus through our own compiler rather than CPython's:
# apython is handed the .py and compiles it itself.  Ratchets against
# tests/compile_floor.txt.
check-source: $(TARGET) lib-pyc
	@PYTHON=$$(test -x $(CPYTHON_BIN) && echo $(CPYTHON_BIN) || echo python3) bash tests/source_probe.sh

# How much of CPython 3.12's own Lib/ can we import?  Ratchets against
# tests/stdlib_floor.txt.  Needs a CPython source checkout; set CPYTHON_LIB
# to point at its Lib/ directory.  Skips cleanly when it is absent.
check-stdlib: $(TARGET)
	@bash tests/stdlib_probe.sh

# CPython's PACKAGE-style test directories -- test_email/, test_unittest/,
# test_asyncio/ and eighteen more.  Every sweep before this one globbed
# Lib/test/test_*.py and so never ran any of them; three segfaulted the first
# time they were tried.  Ratchets against tests/pkg_floor.txt on the passing
# count per directory and on the crash set.  Same CPYTHON_LIB requirement as
# check-stdlib, and skips cleanly without it.
check-pkg: $(TARGET)
	@bash tests/pkg_probe.sh

# The release-candidate measurement: all of Lib/test/test_*.py, and the same
# corpus under CPython for a control.  A report, not a ratchet -- ten minutes
# a side is too long to gate on.  `make check-pkg` and `make check-stdlib`
# are the ratchets over subsets of the same ground.
rc-sweep: $(TARGET)
	@bash tests/rc_sweep.sh ap

rc-sweep-control:
	@bash tests/rc_sweep.sh cp

# Matched file and package suites, scored by test ID.
CPYTHON_BASE ?= $(HOME)/tmp
CPYTHON_BIN ?= $(CPYTHON_BASE)/cpython-build/python
CPYTHON_LIB ?= $(CPYTHON_BASE)/repo/cpython/Lib
conformance: $(TARGET)
	@$(PYTHON) tests/conformance.py --apython ./$(TARGET) \
	    --cpython $(CPYTHON_BIN) --lib $(CPYTHON_LIB)

# The regex engine, diffed against CPython over a few hundred patterns.  Not
# in `make check`: `re` is a Python module, so it comes from $CPYTHON_LIB.
check-re: $(TARGET)
	@bash tests/re_probe.sh

# Every repr(float) the shortest-decimal conversion can be asked for, over a
# corpus far larger than make check can afford.  Not gated by default.
check-dtoa: $(TARGET)
	@bash tests/dtoa_probe.sh

# round(x, ndigits) over ~1.4 million (value, ndigits) pairs: the exact
# integer fast path and the rendering path behind it, against CPython.  Not
# gated by default, for the same reason.
check-round: $(TARGET)
	@bash tests/round_probe.sh

# Run Valgrind Helgrind over the free-threaded test suite.  Builds into its
# own variant directory and binary so default ./apython is untouched.
check-helgrind:
	$(MAKE) HELGRIND=1 NO_INT_FREELIST=1 apython-no-int-freelist-helgrind
	@APYTHON=./apython-no-int-freelist-helgrind bash tests/helgrind_probe.sh

# Run Valgrind Memcheck over the differential suite and the CPython corpus.
check-memcheck:
	$(MAKE) NO_INT_FREELIST=1 apython-no-int-freelist
	@$(PYTHON) tools/memcheck.py

# CPython test suite targets
# The CPython-derived test corpus.  One list, used by both the compile step
# and the run step -- and, later, by the run-from-source variant.
CPYTHON_TESTS = \
	test_int test_float test_bool test_str_ops \
	test_str_methods test_sort test_enumerate test_keywordonlyarg \
	test_augassign test_list test_tuple test_dict \
	test_set test_isinstance test_decorators test_scope \
	test_generators test_unary test_pow test_contains \
	test_exception_variations test_genexps test_listcomps test_raise \
	test_class test_compare test_with test_opcodes \
	test_baseexception test_extcall test_iter test_lambda \
	test_property test_string test_bytes test_builtin \
	test_types test_closures test_dict_extra test_tuple_extra \
	test_set_extra test_list_extra test_controlflow test_math_basic \
	test_global_nonlocal test_unpacking test_inheritance test_del \
	test_assert test_assignment test_exceptions_extra test_generators_extra \
	test_format test_slice_ops test_numeric test_comprehensions \
	test_decorators_extra test_walrus test_match test_datastructures \
	test_exceptions_builtin test_functions test_range_extra test_conditional

gen-cpython-tests: lib-pyc
	@for t in $(CPYTHON_TESTS); do \
	    echo "Compiling tests/cpython/$$t.py..."; \
	    $(PYTHON) -m py_compile tests/cpython/$$t.py || exit 1; \
	done
	@echo "Done."

# The same corpus, compiled by OUR compiler rather than CPython's: apython is
# handed the .py.  Ratchets against tests/cpython_source_floor.txt.  It is a
# harder corpus than tests/ -- it is CPython's own, written to be adversarial --
# and most of the compiler's later bugs were found here.
check-cpython-source: $(TARGET) gen-cpython-tests
	@APYTHON=./$(TARGET) bash tests/cpython_source_probe.sh

check-cpython: $(TARGET) gen-cpython-tests
	@for t in $(CPYTHON_TESTS); do \
	    echo "Running CPython $$t.py..."; \
	    ./$(TARGET) tests/cpython/__pycache__/$$t.cpython-312.pyc || exit 1; \
	done
	@echo "All CPython tests passed."
