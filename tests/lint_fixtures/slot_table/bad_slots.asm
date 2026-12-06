; slot_table fixture: two rows driving one slot, not adjacent

%include "macros.inc"
%include "object.inc"

section .data

slot_table:
    dq sl_lfx_a, PyTypeObject.tp_setattr, 1
    dq sl_lfx_b, PyTypeObject.tp_repr, 2
    dq sl_lfx_c, PyTypeObject.tp_setattr, 1
    dq 0
