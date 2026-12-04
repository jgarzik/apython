# Unclosed socket.socket instances must emit a ResourceWarning with source=self
# and repr(sock) in the message when finalized, including when kept alive only
# through a makefile() stream until that stream is finalized.  Closed or
# detached sockets must not warn.

import gc
import os
import socket
import warnings


def main():
    with warnings.catch_warnings(record=True) as rec:
        warnings.simplefilter("always", ResourceWarning)
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        r = repr(s)
        sid = id(s)
        s = None
        gc.collect()
    msgs = [str(w.message) for w in rec if issubclass(w.category, ResourceWarning)]
    print("unclosed", len(msgs), len(msgs) == 1 and r in msgs[0],
          len(rec) == 1 and id(rec[0].source) == sid)

    # Properly closed socket must not warn
    with warnings.catch_warnings(record=True) as rec:
        warnings.simplefilter("always", ResourceWarning)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM):
            pass
        gc.collect()
    print("closed", len([w for w in rec if issubclass(w.category, ResourceWarning)]))

    # Detached socket must not warn
    with warnings.catch_warnings(record=True) as rec:
        warnings.simplefilter("always", ResourceWarning)
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        fd = s.detach()
        s = None
        gc.collect()
    os.close(fd)
    print("detached", len([w for w in rec if issubclass(w.category, ResourceWarning)]))

    # Socket kept alive by makefile() warns when the file wrapper drops
    with warnings.catch_warnings(record=True) as rec:
        warnings.simplefilter("always", ResourceWarning)
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        f = s.makefile("rb")
        s = None
        gc.collect()
        before = len([w for w in rec if issubclass(w.category, ResourceWarning)])
        f = None
        gc.collect()
        after = len([w for w in rec if issubclass(w.category, ResourceWarning)])
    print("makefile", before, after)


main()
