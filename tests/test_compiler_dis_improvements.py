# Regression test: fused LOAD_GLOBAL NULL flag, call callee co_positions,
# SETUP_ANNOTATIONS line number, f-string BUILD_STRING 1 folding + const dedup,
# and stripping unused trailing None from co_consts.
import dis

# 1. Fused LOAD_GLOBAL (NULL + name) instead of PUSH_NULL + LOAD_GLOBAL
c1 = compile("def f(x):\n    return len(x)\n", "<t>", "exec")
fc1 = [k for k in c1.co_consts if hasattr(k, "co_code")][0]
ins1 = list(dis.get_instructions(fc1))
opnames1 = [i.opname for i in ins1]
print("no_push_null_global:", "PUSH_NULL" not in opnames1)
lg1 = [i for i in ins1 if i.opname == "LOAD_GLOBAL"]
print("load_global_null_bit:", len(lg1) == 1 and (lg1[0].arg & 1) == 1)

# 2. Multi-line call callee co_positions
c2 = compile("f(\n  a,\n  b,\n  c\n)\n", "<t>", "exec")
pos2 = list(c2.co_positions())
# First instruction is RESUME (0, 1, 0, 0), next two are PUSH_NULL + LOAD_NAME f on line 1
print("call_callee_pos:", pos2[1] == (1, 1, 0, 1) and pos2[2] == (1, 1, 0, 1))

# 3. SETUP_ANNOTATIONS line number
c3 = compile("\nx: int = 1\n", "<t>", "exec")
sa3 = [i for i in dis.get_instructions(c3) if i.opname == "SETUP_ANNOTATIONS"]
print("setup_annot_line:", len(sa3) == 1 and sa3[0].starts_line == 2)

# 4. f-string BUILD_STRING 1 omitted & const ' ' deduplicated
c4 = compile('def f(a, b, c, d):\n    return f"{a} {b:4} {c!r} {d!r:4}"\n', "<t>", "exec")
fc4 = [k for k in c4.co_consts if hasattr(k, "co_code")][0]
ins4 = list(dis.get_instructions(fc4))
print("no_build_string_1:", not any(i.opname == "BUILD_STRING" and i.arg == 1 for i in ins4))
print("space_deduped:", fc4.co_consts.count(" ") == 1)
print("four_deduped:", fc4.co_consts.count("4") == 1)

# 5. Strip unused None from co_consts (while preserving docstring slot 0)
c5 = compile('def f(x):\n    "doc"\n    return x\ndef g(x):\n    return x\n', "<t>", "exec")
fc5 = {k.co_name: k for k in c5.co_consts if hasattr(k, "co_code")}
print("f_consts:", fc5["f"].co_consts)
print("g_consts:", fc5["g"].co_consts)
