; Canonical _method_ naming and waived non-method helpers are allowed.
%include "macros.inc"

section .text

DEF_FUNC_LOCAL foo_method_bar
    leave
    ret
END_FUNC foo_method_bar

DEF_FUNC_LOCAL foo_method_len
    leave
    ret
END_FUNC foo_method_len

DEF_FUNC_LOCAL foo_dunder_invoke ; lint: not-a-method (internal helper)
    leave
    ret
END_FUNC foo_dunder_invoke
