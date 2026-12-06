# The Value: One NaN-Boxed 64-Bit Word

This document describes apython's 64-bit NaN-boxed value representation.

## The Encoding

A **Value** is one 64-bit word. Let `high16 = v >> 48`:

| `high16` | Meaning | Decode |
|---|---|---|
| `0x0000` | `PyObject*`, stored **raw**; `v == 0` is NULL | use as-is |
| `0x0001`–`0xFFF1` | float64 | `bits = v - V_F64_OFF` |
| `0xFFF2` | async SLEEP sentinel | `delay_ns = v & V_MASK48` |
| `0xFFF3` | async IO_WAIT sentinel | `fd \| dir<<32 = v & V_MASK48` |
| `0xFFF4`–`0xFFF7` | reserved | — |
| `0xFFF8`–`0xFFFF` | int immediate | `i = v - V_INT_BIAS` |

```
V_F64_OFF    = 0x0001_0000_0000_0000  ; 2^48
V_INT_LO     = 0xFFF8_0000_0000_0000
V_INT_BIAS   = 0xFFFC_0000_0000_0000  ; immediate int range [-2^50, 2^50)
V_NAN_LIM    = 0xFFF1_0000_0000_0000  ; raw doubles at or above this are purified
V_CANON_NAN  = 0x7FF8_0000_0000_0000
V_PTR_MAX_M1 = 0x0000_FFFF_FFFF_FFFE  ; (v-1) <= this means a non-NULL pointer
V_MASK48     = 0x0000_FFFF_FFFF_FFFF  ; payload of an async sentinel
```

The constants live in `src/include/value.inc`. Because x86-64 has no
`cmp r64, imm64`, each constant also has a rip-relative home in `src/val.asm`'s
`.rodata` (`[rel v_*]`).

### Why Pointers Are Raw and Floats Are Offset

Keeping heap pointers raw in low space and shifting doubles up by `2^48` gives
three properties:

- **Zero-cost pointer dereference.** Pointer traffic dominates Python execution;
  masking every pointer would add overhead to every object access.
- **`NULL == 0` survives.** Plain `test reg, reg` error checks and NULL pointer
  fields work without decoding.
- **Doubles cost one `add` / `sub`.** Linux x86-64 user virtual addresses are
  below `2^47` (`high16 == 0`), and non-NaN doubles span `[0, 0xFFF0000000000000]`,
  mapping cleanly into `[0x0001…, 0xFFF1000000000000]` clear of both pointers
  and tags.

### NaN Purification

Raw doubles `>= V_NAN_LIM` are negative NaNs with high mantissa bits set,
including x86's default QNaN (`0xFFF8000000000000`). To prevent collision with
the integer tag range, `V_FROM_F64` canonicalizes them to `V_CANON_NAN`
branchlessly (`cmp` + `cmovae` + `add`). Positive NaNs and `0xFFF0xxxx` NaNs
pass through unchanged. CPython renders every NaN as `nan`, so this is
unobservable from Python.

### Integers

Immediates cover `[-2^50, 2^50)`. Anything wider is boxed into a `PyIntObject`
(starting with the 24-byte `PyObject` header):

```
.ob_ref_local +0 | .ob_ref_shared +4 | .ob_tid +8 | .ob_mutex +12 | .ob_type +16
.alloc +24 (int32, 0) | .size +28 (int32, signed limb count) | .d +32 (limb*) | .limbs +40
```

The value is sign-magnitude: `|.size|` 64-bit limbs, least significant first,
with the sign of `.size`. Up to three limbs (192 bits) sit in the fixed
64-byte block the per-thread free list recycles; a longer integer is one exact
allocation with the limbs running on past `.limbs`. A heap integer is
immutable once published and never holds a value the immediate range covers,
so equal integers have equal representations and no reader takes a lock.

`.alloc`/`.size`/`.d` are GMP's `mpz_t` with `alloc = 0`: any `mpz_*` or
`mpn_*` function may read an integer through `[obj + PyIntObject.mpz]`, and
none may write one in place. `src/pyo/int/arith.asm` does the arithmetic on
(limb pointer, signed count) views -- in registers for operands of up to two
limbs, through the loops in `src/pyo/int/limb.asm` beyond, and through GMP's
`mpn` layer where the thresholds in `object.inc` say it is faster. Code that
still builds a result with `mpz_*` initialises a fresh object's `mpz_t` and
writes that; `int_shrink` then copies a result of up to three limbs back into
the object, and leaves a longer one in GMP's buffer (`alloc != 0`, `.d` outside
the object), which reads the same and which `int_dealloc` returns to GMP.

Every `int64 -> Value` conversion must go through `V_PACK_I64` or
`val_from_i64`, which range-check and box. Operations such as `hash()`, `id()`,
`int.from_bytes`, `time.time_ns`, and GMP conversions can exceed `±2^50`.

### `None`, `True`, and `False`

These have no dedicated tag encoding; they are the immortal heap singletons
`none_singleton`, `bool_true`, and `bool_false`, stored as raw pointers.

## Where Values Live

Every slot stores one 64-bit Value word:

- the value stack (`r13`) and `PyFrame.localsplus`
- `ob_item` for `list` and `tuple`
- `DictEntry.key` / `.value`, and `set` entries
- per-object Python value fields (cells, slices, generator results, exception
  values, `__slots__` members, marshal ref table)
- the `tp_call` argument array (a contiguous slice of the value stack)

## Macros

All value macros live in `src/include/value.inc` (see `STYLE.md` for the full
reference):

| Macro | Purpose |
|---|---|
| `V_TEST_PTR v, scratch` | `ja` branches away on NULL or immediate (`jbe` = non-NULL pointer) |
| `V_TEST_PTR_M [m], scratch` | Same, for a Value in memory |
| `V_TEST_INT_M [m], scratch` | `jae` when int immediate |
| `V_TEST_F64_M [m], scratch` | `jb` when float immediate |
| `V_FROM_F64 v, scratch` / `V_TO_F64 v` | double bits <-> Value |
| `V_PACK_I64 v, scratch` / `V_TO_I64 v` | int64 <-> Value (packing boxes on overflow) |
| `V_INT(n)` | Assemble-time constant Value for `n` in `[-2^50, 2^50)` |
| `INCREF_V v, scratch` | Single compare + branch; no-op unless non-NULL pointer |
| `DECREF_V v, scratch` / `XDECREF_V` | Same shape; NULL-safe, BRC-aware |

`DECREF_V` exploits `NULL == 0` and low pointer space: `lea scratch, [v - 1]` /
`cmp scratch, [rel v_ptr_max_m1]` / `ja skip` tests both "is a pointer" and
"is non-NULL" in one unsigned comparison.

## Testing

- `./apython --selftest-value` tests integer boundaries around `±2^50`, float
  edge cases (signed zero, inf, subnormals, `DBL_MAX`, canonical and x86 NaN,
  purification threshold), NULL/pointer classification, refcount gating,
  `V_INT` / `V_PACK_I64` (immediate and boxed overflow + register preservation),
  async sentinels (`VH_SLEEP` / `VH_IOWAIT` + `v_mask48`), and `int_unwrap`
  (failures report `group*1000 + case + 1`).
- `make INT_STRESS=1` heap-boxes every integer with `|n| >= 8` to exercise
  heap-int paths across `bash tests/run_tests.sh` (not expected to pass
  `check-cpython`, which tests CPython small-int identity).
- `tests/test_nanbox_int.py` and `tests/test_nanbox_float.py` cover the same
  boundaries from Python.
