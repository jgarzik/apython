; Legacy _m_ and _dunder_ method names must be flagged.
%include "macros.inc"

section .text

DEF_FUNC_LOCAL foo_m_bar
    leave
    ret
END_FUNC foo_m_bar

DEF_FUNC_LOCAL foo_dunder_len
    leave
    ret
END_FUNC foo_dunder_len
