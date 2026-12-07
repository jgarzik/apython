# To-Do

Miscellaneous code-health and cleanup items. Delete an item when it is done.

## Code health

- **Named argument slots.** Built-ins index their argument vector as raw
  `[reg + N]`. Name the slots as frame offsets are named, and have lint
  require it.
- **Constant strings in `.rodata`.** Many message and name strings sit in
  `.data`. Moving them makes them read-only and packs the writable section.
- **One naming scheme for methods.** `_method_`, `_m_`, and `_dunder_` name
  the same kind of function across files.
- **Hot-path trims, each to be measured.** `rep stosq` in the allocation
  paths, per-opcode fusion of compare-and-branch, and the `ThreadState`
  save and restore on each call. A generic `CALL` of a type retries
  specialization on every call before it reaches `type_call`. Most
  `lea tmp, [rel type]` + `cmp` guards can compare against the address as
  an immediate once the scratch register is proven dead; a liveness pass
  in lint would make that mechanical. [x86-64.md](x86-64.md) lists the
  open techniques from other interpreters.
- **Bare-function alignment in lint.** `check_alignment` judges only framed
  prologues; `tests/align_probe.py` judges bare functions from the binary. A
  source rule must follow mid-body pushes, and is a known gap in the lint
  self-test.
