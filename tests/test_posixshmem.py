"""Tests for _posixshmem, mmap buffer export, SharedMemory, and os.statvfs."""

import mmap
import multiprocessing.shared_memory as shm
import os
import shutil
import _posixshmem


def test_posixshmem_primitives():
    name = f"/apython_ut_shm_{os.getpid()}"
    fd = _posixshmem.shm_open(name, os.O_CREAT | os.O_EXCL | os.O_RDWR, mode=0o600)
    try:
        os.ftruncate(fd, 16)
        os.write(fd, b"0123456789abcdef")
        fd2 = _posixshmem.shm_open(path=name, flags=os.O_RDONLY)
        try:
            assert os.read(fd2, 16) == b"0123456789abcdef"
        finally:
            os.close(fd2)

        try:
            _posixshmem.shm_open(name, os.O_CREAT | os.O_EXCL | os.O_RDWR)
            raise AssertionError("expected FileExistsError")
        except FileExistsError as exc:
            assert exc.filename == name
    finally:
        os.close(fd)
        _posixshmem.shm_unlink(path=name)

    try:
        _posixshmem.shm_unlink(name)
        raise AssertionError("expected FileNotFoundError")
    except FileNotFoundError as exc:
        assert exc.filename == name

    for bad in ("/a\x00b",):
        try:
            _posixshmem.shm_open(bad, os.O_RDONLY)
            raise AssertionError("expected ValueError")
        except ValueError:
            pass
        try:
            _posixshmem.shm_unlink(bad)
            raise AssertionError("expected ValueError")
        except ValueError:
            pass


def test_mmap_buffer_and_shared_memory():
    m = mmap.mmap(-1, 64)
    mv = memoryview(m)
    assert not mv.readonly and len(mv) == 64
    mv[:8] = b"bufferok"
    assert m[:8] == b"bufferok"
    try:
        m.close()
        raise AssertionError("expected BufferError")
    except BufferError:
        pass
    mv.release()
    m.close()

    s1 = shm.SharedMemory(create=True, size=64)
    try:
        s1.buf[:11] = b"shared-data"
        s2 = shm.SharedMemory(name=s1.name)
        try:
            assert bytes(s2.buf[:11]) == b"shared-data"
        finally:
            s2.close()
    finally:
        s1.close()
        s1.unlink()

    sl = shm.ShareableList([10, "hi", 2.5, False, None])
    try:
        assert list(sl) == [10, "hi", 2.5, False, None]
        sl[1] = "ok"
        assert sl[1] == "ok"
    finally:
        sl.shm.close()
        sl.shm.unlink()


def test_statvfs():
    st = os.statvfs("/")
    assert len(st) == 10
    assert st.f_bsize > 0 and st.f_frsize > 0 and st.f_namemax > 0
    assert isinstance(st.f_fsid, int)
    fd = os.open("/", os.O_RDONLY)
    try:
        st2 = os.fstatvfs(fd)
        st3 = os.statvfs(fd)
        assert st2.f_bsize == st.f_bsize and st3.f_namemax == st.f_namemax
    finally:
        os.close(fd)
    du = shutil.disk_usage("/")
    assert du.total > 0 and du.used >= 0 and du.free >= 0


if __name__ == "__main__":
    test_posixshmem_primitives()
    test_mmap_buffer_and_shared_memory()
    test_statvfs()
    print("posixshmem ok")
