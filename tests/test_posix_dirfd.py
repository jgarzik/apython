"""Differential tests for Phase 2B: *at / dir_fd / fd / follow_symlinks / fwalk."""
import os
import posix
import stat
import tempfile

# 1. supports_* sets
assert os.open in os.supports_dir_fd
assert os.stat in os.supports_dir_fd
assert os.unlink in os.supports_dir_fd
assert os.mkdir in os.supports_dir_fd
assert os.rename in os.supports_dir_fd
assert os.link in os.supports_dir_fd
assert os.symlink in os.supports_dir_fd
assert os.readlink in os.supports_dir_fd
assert os.chmod in os.supports_dir_fd
assert os.chown in os.supports_dir_fd
assert os.access in os.supports_dir_fd
assert os.utime in os.supports_dir_fd
assert os.mkfifo in os.supports_dir_fd
assert os.mknod in os.supports_dir_fd
assert os.listdir in os.supports_fd
assert os.scandir in os.supports_fd
assert os.utime in os.supports_fd
assert os.utime in os.supports_follow_symlinks
assert os.access in os.supports_effective_ids
assert hasattr(os, "fwalk")
print("supports_sets_ok")

with tempfile.TemporaryDirectory() as td:
    dfd = os.open(td, os.O_RDONLY)
    try:
        # open / stat / chmod / chown / access / utime with dir_fd
        fd = os.open("a.txt", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600, dir_fd=dfd)
        os.write(fd, b"hello")
        os.close(fd)

        st = os.stat("a.txt", dir_fd=dfd)
        assert st.st_size == 5
        os.chmod("a.txt", 0o644, dir_fd=dfd)
        assert stat.S_IMODE(os.stat("a.txt", dir_fd=dfd).st_mode) == 0o644
        os.chown("a.txt", -1, -1, dir_fd=dfd)
        assert os.access("a.txt", os.R_OK, dir_fd=dfd)
        assert os.access("a.txt", os.R_OK, dir_fd=dfd, effective_ids=True)

        # utime with dir_fd, fd, ns=, follow_symlinks=False
        os.utime("a.txt", ns=(1_000_000_000, 2_000_000_000), dir_fd=dfd)
        st2 = os.stat("a.txt", dir_fd=dfd)
        assert st2.st_atime_ns == 1_000_000_000 and st2.st_mtime_ns == 2_000_000_000

        fd_u = os.open("a.txt", os.O_RDWR, dir_fd=dfd)
        try:
            os.utime(fd_u, ns=(3_000_000_000, 4_000_000_000))
            st3 = os.fstat(fd_u)
            assert st3.st_atime_ns == 3_000_000_000 and st3.st_mtime_ns == 4_000_000_000
            os.chmod(fd_u, 0o600)
            os.chown(fd_u, -1, -1)
        finally:
            os.close(fd_u)

        # symlink / readlink / lstat / utime(follow_symlinks=False)
        os.symlink("a.txt", "link_a", dir_fd=dfd)
        assert os.readlink("link_a", dir_fd=dfd) == "a.txt"
        assert os.readlink(b"link_a", dir_fd=dfd) == b"a.txt"
        assert stat.S_ISLNK(os.stat("link_a", dir_fd=dfd, follow_symlinks=False).st_mode)
        assert stat.S_ISLNK(os.lstat("link_a", dir_fd=dfd).st_mode)
        os.utime("link_a", ns=(5_000_000_000, 6_000_000_000), dir_fd=dfd, follow_symlinks=False)
        assert os.lstat("link_a", dir_fd=dfd).st_mtime_ns == 6_000_000_000
        assert os.stat("a.txt", dir_fd=dfd).st_mtime_ns == 4_000_000_000

        # link / rename / replace / mkdir / rmdir / unlink
        os.link("a.txt", "hard_a", src_dir_fd=dfd, dst_dir_fd=dfd)
        assert os.stat("hard_a", dir_fd=dfd).st_ino == os.stat("a.txt", dir_fd=dfd).st_ino
        os.rename("hard_a", "moved_a", src_dir_fd=dfd, dst_dir_fd=dfd)
        os.replace("moved_a", "replaced_a", src_dir_fd=dfd, dst_dir_fd=dfd)
        os.unlink("replaced_a", dir_fd=dfd)

        os.mkdir("sub", 0o755, dir_fd=dfd)
        fd_s = os.open("sub/f.txt", os.O_WRONLY | os.O_CREAT, 0o600, dir_fd=dfd)
        os.close(fd_s)

        # listdir(fd) and scandir(fd)
        names = sorted(os.listdir(dfd))
        assert names == ["a.txt", "link_a", "sub"], names
        entries = sorted((e.name, e.is_dir(follow_symlinks=False), e.is_symlink())
                         for e in os.scandir(dfd))
        assert entries == [
            ("a.txt", False, False),
            ("link_a", False, True),
            ("sub", True, False),
        ], entries

        # os.fwalk (str and bytes)
        walked = [(r, sorted(d), sorted(f)) for r, d, f, _ in os.fwalk(td)]
        assert walked == [
            (td, ["sub"], ["a.txt", "link_a"]),
            (os.path.join(td, "sub"), [], ["f.txt"]),
        ], walked

        td_b = os.fsencode(td)
        walked_b = [(r, sorted(d), sorted(f)) for r, d, f, _ in os.fwalk(td_b)]
        assert walked_b == [
            (td_b, [b"sub"], [b"a.txt", b"link_a"]),
            (os.path.join(td_b, b"sub"), [], [b"f.txt"]),
        ], walked_b

        os.unlink("sub/f.txt", dir_fd=dfd)
        os.rmdir("sub", dir_fd=dfd)
        os.unlink("link_a", dir_fd=dfd)
        os.unlink("a.txt", dir_fd=dfd)
    finally:
        os.close(dfd)

print("dirfd_fwalk_ok")
