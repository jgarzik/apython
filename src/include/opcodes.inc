; opcodes.inc - Python 3.12 opcode definitions

%ifndef OPCODES_INC
%define OPCODES_INC

; Python 3.12 opcodes
OP_CACHE                     equ 0
OP_POP_TOP                   equ 1
OP_PUSH_NULL                 equ 2
OP_INTERPRETER_EXIT          equ 3
OP_END_FOR                   equ 4
OP_END_SEND                  equ 5
OP_NOP                       equ 9
OP_UNARY_NEGATIVE            equ 11
OP_UNARY_NOT                 equ 12
OP_UNARY_INVERT              equ 15
OP_RESERVED                  equ 17
OP_BINARY_SUBSCR             equ 25
OP_BINARY_SLICE              equ 26
OP_STORE_SLICE               equ 27
OP_GET_LEN                   equ 30
OP_MATCH_MAPPING             equ 31
OP_MATCH_SEQUENCE            equ 32
OP_MATCH_KEYS                equ 33
OP_PUSH_EXC_INFO             equ 35
OP_CHECK_EXC_MATCH           equ 36
OP_CHECK_EG_MATCH            equ 37
OP_WITH_EXCEPT_START         equ 49
OP_GET_AITER                 equ 50
OP_GET_ANEXT                 equ 51
OP_BEFORE_ASYNC_WITH         equ 52
OP_BEFORE_WITH               equ 53
OP_END_ASYNC_FOR             equ 54
OP_CLEANUP_THROW             equ 55
OP_STORE_SUBSCR              equ 60
OP_DELETE_SUBSCR              equ 61
OP_GET_ITER                  equ 68
OP_GET_YIELD_FROM_ITER       equ 69
OP_LOAD_BUILD_CLASS          equ 71
OP_LOAD_ASSERTION_ERROR      equ 74
OP_RETURN_GENERATOR          equ 75
OP_RETURN_VALUE              equ 83
OP_SETUP_ANNOTATIONS         equ 85
OP_LOAD_LOCALS               equ 87
OP_POP_EXCEPT                equ 89
OP_HAVE_ARGUMENT             equ 90
OP_STORE_NAME                equ 90
OP_DELETE_NAME               equ 91
OP_UNPACK_SEQUENCE           equ 92
OP_FOR_ITER                  equ 93
OP_UNPACK_EX                 equ 94
OP_STORE_ATTR                equ 95
OP_DELETE_ATTR               equ 96
OP_STORE_GLOBAL              equ 97
OP_DELETE_GLOBAL              equ 98
OP_SWAP                      equ 99
OP_LOAD_CONST                equ 100
OP_LOAD_NAME                 equ 101
OP_BUILD_TUPLE               equ 102
OP_BUILD_LIST                equ 103
OP_BUILD_SET                 equ 104
OP_BUILD_MAP                 equ 105
OP_LOAD_ATTR                 equ 106
OP_COMPARE_OP                equ 107
OP_IMPORT_NAME               equ 108
OP_IMPORT_FROM               equ 109
OP_JUMP_FORWARD              equ 110
OP_POP_JUMP_IF_FALSE         equ 114
OP_POP_JUMP_IF_TRUE          equ 115
OP_LOAD_GLOBAL               equ 116
OP_IS_OP                     equ 117
OP_CONTAINS_OP               equ 118
OP_RERAISE                   equ 119
OP_COPY                      equ 120
OP_RETURN_CONST              equ 121
OP_BINARY_OP                 equ 122
OP_SEND                      equ 123
OP_LOAD_FAST                 equ 124
OP_STORE_FAST                equ 125
OP_DELETE_FAST               equ 126
OP_LOAD_FAST_CHECK           equ 127
OP_POP_JUMP_IF_NOT_NONE      equ 128
OP_POP_JUMP_IF_NONE          equ 129
OP_RAISE_VARARGS             equ 130
OP_GET_AWAITABLE             equ 131
OP_MAKE_FUNCTION             equ 132
OP_BUILD_SLICE               equ 133
OP_JUMP_BACKWARD_NO_INTERRUPT equ 134
OP_MAKE_CELL                 equ 135
OP_LOAD_CLOSURE              equ 136
OP_LOAD_DEREF                equ 137
OP_STORE_DEREF               equ 138
OP_DELETE_DEREF              equ 139
OP_JUMP_BACKWARD             equ 140
OP_LOAD_SUPER_ATTR           equ 141
OP_CALL_FUNCTION_EX          equ 142
OP_LOAD_FAST_AND_CLEAR       equ 143
OP_EXTENDED_ARG              equ 144
OP_LIST_APPEND               equ 145
OP_SET_ADD                   equ 146
OP_MAP_ADD                   equ 147
OP_COPY_FREE_VARS            equ 149
OP_YIELD_VALUE               equ 150
OP_RESUME                    equ 151
OP_MATCH_CLASS               equ 152
OP_FORMAT_VALUE              equ 155
OP_BUILD_CONST_KEY_MAP       equ 156
OP_BUILD_STRING              equ 157
OP_LIST_EXTEND               equ 162
OP_SET_UPDATE                equ 163
OP_DICT_MERGE                equ 164
OP_DICT_UPDATE               equ 165
OP_CALL                      equ 171
OP_KW_NAMES                  equ 172
OP_CALL_INTRINSIC_1          equ 173
OP_CALL_INTRINSIC_2          equ 174
OP_LOAD_FROM_DICT_OR_GLOBALS equ 175
OP_LOAD_FROM_DICT_OR_DEREF   equ 176

; BINARY_OP argument constants
NB_ADD              equ 0
NB_AND              equ 1
NB_FLOOR_DIVIDE     equ 2
NB_LSHIFT           equ 3
NB_MATRIX_MULTIPLY  equ 4
NB_MULTIPLY         equ 5
NB_REMAINDER        equ 6
NB_OR               equ 7
NB_POWER            equ 8
NB_RSHIFT           equ 9
NB_SUBTRACT         equ 10
NB_TRUE_DIVIDE      equ 11
NB_XOR              equ 12
NB_INPLACE_ADD      equ 13
NB_INPLACE_AND      equ 14
NB_INPLACE_FLOOR_DIVIDE equ 15
NB_INPLACE_LSHIFT   equ 16
NB_INPLACE_MATRIX_MULTIPLY equ 17
NB_INPLACE_MULTIPLY equ 18
NB_INPLACE_REMAINDER equ 19
NB_INPLACE_OR       equ 20
NB_INPLACE_POWER    equ 21
NB_INPLACE_RSHIFT   equ 22
NB_INPLACE_SUBTRACT equ 23
NB_INPLACE_TRUE_DIVIDE equ 24
NB_INPLACE_XOR      equ 25

; Number of CACHE entries following each opcode
; (inline cache slots, each 2 bytes)

; COMPARE_OP argument encoding in Python 3.12
; The argument is (comparison_op << 4) | predicate_mask
; But for the basic comparison ops:
CMP_LT equ 0
CMP_LE equ 1
CMP_EQ equ 2
CMP_NE equ 3
CMP_GT equ 4
CMP_GE equ 5

; ============================================================================
; CPython-matching specialized opcodes (renumbered to CPython 3.12 values)
;
; The interpreter rewrites a generic opcode into one of these on first
; execution once it observes the site's operand types.  They occupy numbers
; CPython 3.12 uses for specialization, never appear in compiled bytecode or
; .pyc files, and have all-zero op_meta rows, so each specialized opcode must
; occupy EXACTLY as many bytes as the generic opcode it replaces.
; ============================================================================

; BINARY_OP specializations (replace BINARY_OP, 2 bytes, 1 CACHE)
OP_BINARY_OP_ADD_FLOAT       equ 6
OP_BINARY_OP_ADD_INT         equ 7
OP_BINARY_OP_MULTIPLY_FLOAT  equ 13
OP_BINARY_OP_MULTIPLY_INT    equ 14
OP_BINARY_OP_SUBTRACT_FLOAT  equ 16
OP_BINARY_OP_SUBTRACT_INT    equ 18

; BINARY_OP INPLACE_ADD_UNICODE (replace BINARY_OP, 2 bytes, 1 CACHE)
OP_BINARY_OP_INPLACE_ADD_UNICODE equ 10

; BINARY_SUBSCR specializations (replace BINARY_SUBSCR, 2 bytes, 1 CACHE)
OP_BINARY_SUBSCR_LIST_INT    equ 21
OP_BINARY_SUBSCR_TUPLE_INT   equ 22

; CALL specializations (replace CALL, 2 bytes, 3 CACHE)
OP_CALL_PY_EXACT_ARGS        equ 23
OP_CALL_BOUND_METHOD         equ 24
OP_CALL_BUILTIN_METHOD       equ 28
OP_CALL_TYPE_PLAIN           equ 29
OP_CALL_TYPE_INIT            equ 34

; COMPARE_OP specializations (replace COMPARE_OP, 2 bytes, 1 CACHE)
OP_COMPARE_OP_FLOAT          equ 57
OP_COMPARE_OP_INT            equ 58

; FOR_ITER specializations (replace FOR_ITER, 2 bytes, 1 CACHE)
OP_FOR_ITER_LIST             equ 62
OP_FOR_ITER_RANGE            equ 64

; LOAD_ATTR specializations (replace LOAD_ATTR, 2 bytes, 9 CACHE)
OP_LOAD_ATTR_INSTANCE_VALUE  equ 73
OP_LOAD_ATTR_SLOT            equ 76
OP_LOAD_ATTR_PROPERTY        equ 77
OP_LOAD_ATTR_MODULE          equ 78
OP_LOAD_ATTR_METHOD_NO_DICT  equ 81
OP_LOAD_ATTR_METHOD_WITH_VALUES equ 82

; LOAD_GLOBAL specializations (replace LOAD_GLOBAL, 2 bytes, 4 CACHE)
OP_LOAD_GLOBAL_BUILTIN       equ 111
OP_LOAD_GLOBAL_MODULE        equ 112

; STORE_ATTR specializations (replace STORE_ATTR, 2 bytes, 4 CACHE)
OP_STORE_ATTR_INSTANCE_VALUE equ 113
OP_STORE_ATTR_SLOT           equ 148
OP_STORE_ATTR_PROPERTY       equ 153

; STORE_SUBSCR specialization (replace STORE_SUBSCR, 2 bytes, 1 CACHE)
OP_STORE_SUBSCR_LIST_INT     equ 160

; UNPACK_SEQUENCE specializations (replace UNPACK_SEQUENCE, 2 bytes, 1 CACHE)
OP_UNPACK_SEQUENCE_LIST      equ 161
OP_UNPACK_SEQUENCE_TUPLE     equ 166
OP_UNPACK_SEQUENCE_TWO_TUPLE equ 167

; ============================================================================
; apython-only specialized opcodes and fused superinstructions
;
; These occupy slots 200..213.  They are apython extensions that never appear
; in CPython bytecode, and have all-zero op_meta rows.
; ============================================================================

; BINARY_OP specializations (replace BINARY_OP, 2 bytes, 1 CACHE)
OP_BINARY_OP_TRUEDIV_FLOAT   equ 200
OP_BINARY_OP_FLOORDIV_INT    equ 201
OP_BINARY_OP_AND_INT         equ 202
OP_BINARY_OP_OR_INT          equ 203
OP_BINARY_OP_XOR_INT         equ 204
OP_BINARY_OP_REMAINDER_INT   equ 205
OP_BINARY_OP_LSHIFT_INT      equ 206
OP_BINARY_OP_RSHIFT_INT      equ 207
OP_BINARY_OP_POWER_INT       equ 208
OP_BINARY_OP_TRUEDIV_INT     equ 209

; COMPARE_OP fused with trailing POP_JUMP_IF_{FALSE,TRUE} (2 bytes, 1 CACHE).
; All slots >= 210 so eval_hook_thunk un-fuses them to OP_COMPARE_OP automatically.
; Six int opcodes cover all 12 (LT|LE|EQ|NE|GT|GE) x (JF|JT) pairs (total order);
; ten float opcodes cover all 12 pairs with full NaN semantics.
OP_COMPARE_OP_INT_JUMP_AE    equ 210 ; LT+JF / GE+JT (jump if a >= b)
OP_COMPARE_OP_INT_JUMP_A     equ 211 ; LE+JF / GT+JT (jump if a > b)
OP_COMPARE_OP_FLOAT_LT_JF    equ 212 ; LT+JF (ucomisd r, l; jbe)
OP_COMPARE_OP_FLOAT_LE_JF    equ 213 ; LE+JF (ucomisd r, l; jb)

; Data-driven superinstructions (slots 214..222; second instruction stays intact
; in co_code so mid-pair jump targets remain valid and code_despecialize_buf
; restores canonical bytecode by rewriting only the first opcode byte).
OP_LOAD_FAST_LOAD_FAST          equ 214 ; LOAD_FAST + LOAD_FAST
OP_STORE_FAST_LOAD_FAST         equ 215 ; STORE_FAST + LOAD_FAST
OP_LOAD_FAST_LOAD_CONST         equ 216 ; LOAD_FAST + LOAD_CONST
OP_STORE_FAST_JUMP_BACKWARD     equ 217 ; STORE_FAST + JUMP_BACKWARD
OP_LOAD_CONST_STORE_FAST        equ 218 ; LOAD_CONST + STORE_FAST
OP_BINARY_OP_ADD_INT_STORE_FAST equ 219 ; BINARY_OP_ADD_INT + STORE_FAST (2B CACHE)
OP_BINARY_OP_SUBTRACT_INT_STORE_FAST equ 220 ; BINARY_OP_SUBTRACT_INT + STORE_FAST (2B CACHE)
OP_FOR_ITER_RANGE_STORE_FAST    equ 221 ; FOR_ITER_RANGE + STORE_FAST (2B CACHE)
OP_CALL_LIST_APPEND_POP         equ 222 ; CALL 1 (list.append) + POP_TOP (6B CACHE)

; Remaining per-opcode compare-and-branch fusions (slots 223..234, all >= 210)
OP_COMPARE_OP_INT_JUMP_NE    equ 223 ; EQ+JF / NE+JT (jump if a != b)
OP_COMPARE_OP_INT_JUMP_E     equ 224 ; NE+JF / EQ+JT (jump if a == b)
OP_COMPARE_OP_INT_JUMP_BE    equ 225 ; GT+JF / LE+JT (jump if a <= b)
OP_COMPARE_OP_INT_JUMP_B     equ 226 ; GE+JF / LT+JT (jump if a < b)
OP_COMPARE_OP_FLOAT_GT_JF    equ 227 ; GT+JF (ucomisd l, r; jbe)
OP_COMPARE_OP_FLOAT_GE_JF    equ 228 ; GE+JF (ucomisd l, r; jb)
OP_COMPARE_OP_FLOAT_LT_JT    equ 229 ; LT+JT (ucomisd r, l; ja)
OP_COMPARE_OP_FLOAT_LE_JT    equ 230 ; LE+JT (ucomisd r, l; jae)
OP_COMPARE_OP_FLOAT_GT_JT    equ 231 ; GT+JT (ucomisd l, r; ja)
OP_COMPARE_OP_FLOAT_GE_JT    equ 232 ; GE+JT (ucomisd l, r; jae)
OP_COMPARE_OP_FLOAT_NE_JT    equ 233 ; EQ+JF / NE+JT (ucomisd l, r; jp/jne)
OP_COMPARE_OP_FLOAT_EQ_JT    equ 234 ; EQ+JT / NE+JF (ucomisd l, r; !jp && je)
OP_COMPARE_OP_STR_EQ         equ 235 ; exact-str == / != (1 CACHE)
OP_COMPARE_OP_STR_NE_JT      equ 236 ; exact-str EQ+JF / NE+JT (jump if !=)
OP_COMPARE_OP_STR_EQ_JT      equ 237 ; exact-str EQ+JT / NE+JF (jump if ==)

; MAKE_FUNCTION flags
MAKE_FUNC_DEFAULTS  equ 0x01
MAKE_FUNC_KWDEFAULTS equ 0x02
MAKE_FUNC_ANNOTATIONS equ 0x04
MAKE_FUNC_CLOSURE   equ 0x08

; co_flags constants (CPython 3.12).  Single source of truth shared by the
; compiler and runtime (src/pyo/func.asm).
CO_OPTIMIZED        equ 0x01
CO_NEWLOCALS        equ 0x02
CO_VARARGS          equ 0x04
CO_VARKEYWORDS      equ 0x08
CO_NESTED           equ 0x10
CO_GENERATOR        equ 0x20
CO_COROUTINE        equ 0x80
CO_ITERABLE_COROUTINE equ 0x100
CO_ASYNC_GENERATOR  equ 0x200
; PEP 563.  Set on every code object compiled from a file that said
; `from __future__ import annotations`, and read back by compile() and exec()
; so that a source compiled from inside such a file inherits it -- which is
; CPython's rule, and the reason the flag is on the CODE rather than only in
; the compiler.
CO_FUTURE_ANNOTATIONS equ 0x1000000
CO_FUTURE_BARRY_AS_BDFL equ 0x400000

; CALL_INTRINSIC_1 / _2 selectors, matching CPython 3.12's intrinsics table.
INTRINSIC_1_INVALID          equ 0
INTRINSIC_PRINT              equ 1
INTRINSIC_IMPORT_STAR        equ 2
INTRINSIC_STOPITERATION_ERROR equ 3
INTRINSIC_ASYNC_GEN_WRAP     equ 4
INTRINSIC_UNARY_POSITIVE     equ 5
INTRINSIC_LIST_TO_TUPLE      equ 6
INTRINSIC_TYPEVAR            equ 7
INTRINSIC_PARAMSPEC          equ 8
INTRINSIC_TYPEVARTUPLE       equ 9
INTRINSIC_SUBSCRIPT_GENERIC  equ 10
INTRINSIC_TYPEALIAS          equ 11

; CALL_INTRINSIC_2 selectors.
INTRINSIC_PREP_RERAISE_STAR  equ 1

; co_localspluskinds bytes.  apython never reads this field, but emitting it
; correctly costs nothing and keeps introspection honest if it is ever wired up.
CO_FAST_LOCAL       equ 0x20
CO_FAST_CELL        equ 0x40
CO_FAST_FREE        equ 0x80

%endif ; OPCODES_INC
