# The Value: one NaN-boxed 64-bit word

Every Python value in apython is one 64-bit word. This document defines the
encoding, explains why it has this shape, and lists the rules code must follow
to keep it sound. The macros that read and write Values are documented in
[asm-style.md](asm-style.md#values).

## Encoding

Let `high16 = v >> 48`:

| `high16` | Meaning | Decode |
|---|---|---|
| `0x0000` | `PyObject*`, stored raw; `v == 0` is NULL | Use as-is |
| `0x0001`-`0xFFF1` | float64, never a NaN | `bits = v - V_F64_OFF` |
| `0xFFF2` | Async sleep sentinel | `delay_ns = v & V_MASK48` |
| `0xFFF3` | Async I/O-wait sentinel | `fd \| dir<<32 = v & V_MASK48` |
| `0xFFF4`-`0xFFF7` | Reserved | |
| `0xFFF8`-`0xFFFF` | Integer immediate | `i = v - V_INT_BIAS` |

```nasm
V_F64_OFF    equ 0x0001000000000000 ; 2^48
V_INT_LO     equ 0xFFF8000000000000
V_INT_BIAS   equ 0xFFFC000000000000 ; immediate range [-2^50, 2^50)
V_INF_X2     equ 0xFFE0000000000000 ; an infinity's bits, doubled; above = NaN
V_PTR_MAX_M1 equ 0x0000FFFFFFFFFFFE ; (v-1) <= this means non-NULL pointer
V_MASK48     equ 0x0000FFFFFFFFFFFF ; payload of an async sentinel
```

The constants live in `src/include/value.inc`. x86-64 has no
`cmp r64, imm64`, so each also has a rip-relative home in `src/val.asm`
(`[rel v_*]`).

`None`, `True`, and `False` have no tag. They are immortal heap singletons
stored as raw pointers.

## Why pointers are raw and floats are offset

- **Pointer dereference costs nothing.** Pointer traffic dominates Python
  execution; masking every pointer would tax every object access.
- **`NULL == 0` survives.** A plain `test reg, reg` checks an error return or
  an empty field with no decoding.
- **A float costs one `add` or `sub`.** Linux x86-64 user addresses are below
  `2^47`, and non-NaN doubles span `[0, 0xFFF0000000000000]`. Shifting
  doubles up by `2^48` places them clear of both pointers and tags.
- **One comparison classifies a reference.** `lea scratch, [v - 1]` then
  `cmp scratch, [rel v_ptr_max_m1]` tests "is a pointer" and "is non-NULL"
  together, so a refcount operation on an arbitrary Value is one compare and
  one branch.

## A NaN is an object

A NaN is the one float with an identity: `x in [x]` is true of one NaN and
false of another, and its sign and payload are readable. So a NaN is a heap
`PyFloatObject` of exact type `float`, and an immediate float is never a NaN.

- **`V_FROM_F64` returns an owned Value.** It doubles the bits, which drops
  the sign, and compares with `V_INF_X2`; a NaN takes the cold path to
  `val_box_f64_p`. The result needs a `DECREF_V` like any other Value.
- **`V_FROM_F64_TMP` makes a borrowed one.** It folds a NaN to one immediate
  bit pattern, for an argument to a function that only reads the number. Its
  result must not reach Python.
- **"Is a float immediate" is not "is a float".** Use `V_FLOAT_BITS_OR` to
  read any float, subclasses included, and `V_EXACT_FLOAT_BITS_OR` for an
  exact one. Both accept the heap form.
- **Returning self is returning the object.** `+x`, `float(x)`, `x.real`, and
  `x.conjugate()` hand back the operand and take a reference to it.

## Integers

Immediates cover `[-2^50, 2^50)`. Anything wider is a heap `PyIntObject`:

```text
+0   OB_HEAD   the 24-byte object header
+24  alloc     int32, 0
+28  size      int32, signed limb count
+32  d         pointer to the limbs
+40  limbs     64-bit limbs, least significant first
```

- **Sign-magnitude.** `|size|` limbs carry the magnitude and the sign of
  `size` is the sign of the value.
- **Canonical.** A heap integer never holds a value the immediate range
  covers, so equal integers have equal representations.
- **Immutable once published.** No reader takes a lock.
- **Small and large.** Up to three limbs sit in a fixed block that a
  per-thread free list recycles. A longer integer is one exact allocation
  with the limbs running past `limbs`.
- **A read-only `mpz_t` view.** `alloc`, `size`, and `d` are GMP's `mpz_t`
  with `alloc = 0`. Any `mpz_*` or `mpn_*` function may read an integer
  through `[obj + PyIntObject.mpz]`; none may write one in place.

`src/pyo/int/arith.asm` computes on (limb pointer, signed count) views: in
registers for operands of up to two limbs, through the loops in
`src/pyo/int/limb.asm` beyond that, and through GMP's `mpn` layer above the
thresholds in `object.inc`. Code that builds a result with `mpz_*` writes a
fresh object and calls `int_shrink`, which copies a short result back into
the object and leaves a long one in GMP's buffer for `int_dealloc` to return.

## Where Values live

Every one of these slots holds one Value word:

- the value stack (`r13`) and `PyFrame.localsplus`
- `ob_item` of `list` and `tuple`
- `DictEntry.key` and `.value`, and `set` entries
- per-object Python fields: cells, slices, generator results, exception
  values, `__slots__` members
- the `tp_call` argument array, a contiguous slice of the value stack

## Rules

- **Box every int64.** Convert an int64 to a Value only through `V_PACK_I64`,
  `VPUSH_INT`, or `val_from_i64`, which range-check and box. `hash()`,
  `id()`, `int.from_bytes`, `time.time_ns`, and GMP conversions all exceed
  `2^50`.
- **Classify before dereferencing.** A Value from a constant table, a
  container, or the stack may be an immediate.
- **Encode once, decode once.** Never tail-jump from one packing function
  into another, or decode a result that is already a Value. The symptom is a
  number off by `2^48` or `V_INT_BIAS`, not a crash.
- **Never mutate a published integer.** Lint rejects a mutating `__gmpz_*`
  call on one.

## Testing

- `./apython --selftest-value` checks the integer boundaries around `2^50`,
  float edge cases (signed zero, infinities, subnormals, boxed NaNs),
  pointer classification, refcount gating, and the
  async sentinels. A failure reports `group*1000 + case + 1`.
- `make INT_STRESS=1` builds `./apython-int-stress-8`, which heap-boxes every
  integer with `|n| >= 8` so the ordinary suite exercises the heap paths:
  `APYTHON=./apython-int-stress-8 bash tests/run_tests.sh`.
- `make FLOAT_STRESS=1` builds `./apython-float-stress`, which heap-boxes
  every float, so a path that forgets the heap form fails on ordinary
  numbers and one that forgets to release it leaks visibly.
- `tests/test_nan_object.py` covers the identity, sign, and payload of a NaN.
- `tests/test_nanbox_int.py` and `tests/test_nanbox_float.py` cover the same
  boundaries from Python.
