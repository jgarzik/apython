; hashlib.inc - what the hash objects of _hashlib and _blake2 have in common.

%ifndef HASHLIB_INC
%define HASHLIB_INC

HC_DETACH_FROM  equ 2048        ; hashing this much is worth letting others run

struc PyHashObject              ; HASH, HASHXOF and HMAC
    OB_HEAD
    .ctx:   resq 1              ; EVP_MD_CTX*, or an HMAC's HMAC_CTX*
    .lock:  resq 1              ; the futex word hc_lock takes
endstruc

%endif ; HASHLIB_INC
