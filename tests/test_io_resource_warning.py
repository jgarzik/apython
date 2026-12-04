# Unclosed _io streams (FileIO, Buffered*, TextIOWrapper) must emit a single
# ResourceWarning with source=self when finalized, suppress it when
# closefd=False or for in-memory streams, collect cyclic streams while flushing
# data, and honour subclass __del__/close/flush overrides.

import gc
import inspect
import io
import os
import tempfile
import warnings
import weakref


def check_unclosed(path, mode, **kwargs):
    with warnings.catch_warnings(record=True) as rec:
        warnings.simplefilter("always", ResourceWarning)
        f = open(path, mode, **kwargs)
        r = repr(f)
        f_id = id(f)
        cur = inspect.currentframe()
        drop_file = cur.f_code.co_filename
        drop_line = cur.f_lineno + 1
        f = None
        gc.collect()
    msgs = [str(w.message) for w in rec if issubclass(w.category, ResourceWarning)]
    has_repr = len(msgs) == 1 and r in msgs[0]
    has_src = len(rec) == 1 and id(rec[0].source) == f_id
    has_loc = len(rec) == 1 and rec[0].filename == drop_file and rec[0].lineno == drop_line
    return len(msgs), has_repr, has_src, has_loc


def main():
    fd, path = tempfile.mkstemp(prefix="apy_rw_")
    os.close(fd)
    try:
        print("raw", check_unclosed(path, "wb", buffering=0))
        print("bufw", check_unclosed(path, "wb"))
        print("bufr", check_unclosed(path, "rb"))
        print("text", check_unclosed(path, "w", encoding="utf-8"))

        # closefd=False must not warn
        r_fd, w_fd = os.pipe()
        try:
            with warnings.catch_warnings(record=True) as rec:
                warnings.simplefilter("always", ResourceWarning)
                f = open(r_fd, "rb", closefd=False)
                f = None
                gc.collect()
            print("closefd_false", len([w for w in rec if issubclass(w.category, ResourceWarning)]))
        finally:
            os.close(r_fd)
            os.close(w_fd)

        # In-memory streams must not warn
        with warnings.catch_warnings(record=True) as rec:
            warnings.simplefilter("always", ResourceWarning)
            b = io.BytesIO(b"abc")
            s = io.StringIO("abc")
            b = s = None
            gc.collect()
        print("inmem", len([w for w in rec if issubclass(w.category, ResourceWarning)]))

        # Cyclic BufferedWriter flushes and warns once
        with warnings.catch_warnings(record=True) as rec:
            warnings.simplefilter("always", ResourceWarning)
            raw = io.FileIO(path, "wb")
            bw = io.BufferedWriter(raw)
            bw.write(b"flushed!")
            bw.self_ref = bw
            wr = weakref.ref(bw)
            del bw
            gc.collect()
            del raw
        with open(path, "rb") as check:
            data = check.read()
        print("cycle_bw", wr() is None, data, len([w for w in rec if issubclass(w.category, ResourceWarning)]))

        # Subclass __del__ -> close -> flush order on FileIO and BufferedWriter
        rec_f = []
        class MyFileIO(io.FileIO):
            def __del__(self):
                rec_f.append(1)
                super().__del__()
            def close(self):
                rec_f.append(2)
                super().close()
            def flush(self):
                rec_f.append(3)
                super().flush()

        with warnings.catch_warnings(record=True) as rec:
            warnings.simplefilter("always", ResourceWarning)
            f = MyFileIO(path, "wb")
            f.write(b"xyz")
            del f
            gc.collect()
        print("sub_fileio", rec_f, len([w for w in rec if issubclass(w.category, ResourceWarning)]))

        rec_b = []
        class MyBW(io.BufferedWriter):
            def __del__(self):
                rec_b.append(1)
                super().__del__()
            def close(self):
                rec_b.append(2)
                super().close()
            def flush(self):
                rec_b.append(3)
                super().flush()

        with warnings.catch_warnings(record=True) as rec:
            warnings.simplefilter("always", ResourceWarning)
            f = MyBW(io.FileIO(path, "wb"))
            del f
            gc.collect()
        print("sub_bw", rec_b, len([w for w in rec if issubclass(w.category, ResourceWarning)]))

        # FileIO.closefd attribute and EBADF on close
        with io.FileIO(path, "rb") as f:
            cf = f.closefd
        print("closefd_attr", cf)
        f = io.FileIO(path, "rb")
        os.close(f.fileno())
        try:
            f.close()
            ebadf = False
        except OSError:
            ebadf = True
        print("ebadf_on_close", ebadf)
    finally:
        if os.path.exists(path):
            os.unlink(path)


main()
