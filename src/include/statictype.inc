; statictype.inc - a static type object, by the slots it has.
;
;   TYPE_BEGIN foo_type, foo_name, PyFoo_size
;       TYPE_SLOT tp_dealloc, foo_dealloc
;       TYPE_SLOT tp_flags, TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL
;   TYPE_END
;
; The slots go in the order struc PyTypeObject has them; what is left out is 0.
%ifndef STATICTYPE_INC
%define STATICTYPE_INC

%macro TYPE_BEGIN 3             ; %1 = label, %2 = tp_name, %3 = tp_basicsize
align 8
global %1
%1:
istruc PyTypeObject
    at PyObject.ob_ref_local, dq 0x00000000FFFFFFFF ; immortal
    at PyObject.ob_type, dq type_type
    at PyTypeObject.tp_name, dq %2
    at PyTypeObject.tp_basicsize, dq %3
%endmacro

%macro TYPE_SLOT 2
    at PyTypeObject.%1, dq %2
%endmacro

%macro TYPE_END 0
iend
%endmacro

%endif ; STATICTYPE_INC
