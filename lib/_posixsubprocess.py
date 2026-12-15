"""_posixsubprocess - the fork-and-exec `subprocess` is built on.

`subprocess` calls `fork_exec`, and reads errors back through `errpipe_write`
using CPython's `<class>:<hex errno>:<message>` protocol (`noexec` /
`noexec:chdir` for pre-exec OSError failures).
"""

import posix as _posix
import signal as _sig
import sys as _sys

_RESTORE_SIGNALS = tuple(
    num for num in (
        getattr(_sig, _name, None)
        for _name in ("SIGPIPE", "SIGXFZ", "SIGXFSZ")
    )
    if num is not None
)


def _write_error(errpipe_write, exc_type, errno_num, what):
    """The child's half of the error protocol."""
    try:
        msg = ("%s:%x:%s" % (exc_type, errno_num, what)).encode("utf-8",
                                                                "replace")
        _posix.write(errpipe_write, msg)
    except Exception:
        pass


def _close_inherited(fds_to_keep, low=3):
    """Shut every descriptor >= low that is not on the keep list."""
    keep = sorted(set(int(fd) for fd in (fds_to_keep or ())))
    for fd in keep:
        if fd >= low:
            if fd > low:
                _posix.closerange(low, fd)
            low = fd + 1
    _posix.closerange(low, 0x7FFFFFFF)


_F_DUPFD_CLOEXEC = 1030


def _dup_above_2(fd, avoid):
    """Dup fd to a descriptor >= 3 not in avoid."""
    new_fd = _posix._fcntl(fd, _F_DUPFD_CLOEXEC, 3)
    while new_fd in avoid:
        nxt = _posix._fcntl(new_fd, _F_DUPFD_CLOEXEC, new_fd + 1)
        _posix.close(new_fd)
        new_fd = nxt
    return new_fd


def fork_exec(args, executable_list, close_fds, fds_to_keep, cwd, env_list,
              p2cread, p2cwrite, c2pread, c2pwrite, errread, errwrite,
              errpipe_read, errpipe_write, restore_signals, start_new_session,
              process_group, gid, gids, uid, umask, preexec_fn,
              allow_vfork=False):
    """Fork, wire the three pipes up, apply credentials/session/cwd, and exec."""
    if args is None:
        raise ValueError("no args to exec")
    if not isinstance(fds_to_keep, tuple):
        raise TypeError("fds_to_keep must be a tuple")
    prev_fd = -1
    for fd in fds_to_keep:
        if not isinstance(fd, int):
            raise ValueError("bad value(s) in fds_to_keep")
        if fd < 0 or fd <= prev_fd or fd > 0x7FFFFFFF:
            raise ValueError("bad value(s) in fds_to_keep")
        prev_fd = fd
    if preexec_fn is not None and _sys.is_finalizing():
        raise RuntimeError("preexec_fn not supported at interpreter shutdown")
    if gids is not None:
        if not isinstance(gids, list):
            raise TypeError("setgroups argument must be a list")
        for g in gids:
            if not isinstance(g, int):
                raise TypeError("extra_groups must be integers")
            if g < 0 or g > 0xFFFFFFFF:
                raise ValueError("invalid group id")
    if isinstance(args, (str, bytes)):
        raise TypeError("args must be a sequence")
    argv = [a if isinstance(a, bytes) else _fsencode(a) for a in args]
    if executable_list is None or isinstance(executable_list, (str, bytes)):
        raise TypeError("executable_list must be a sequence")
    exes = [_fsencode(e) for e in executable_list]
    cwd_bytes = None
    if cwd is not None:
        cwd_bytes = _fsencode(cwd)
    envv = None
    if env_list is not None:
        if isinstance(env_list, (str, bytes)):
            raise TypeError("env_list must be a sequence")
        envv = [e if isinstance(e, bytes) else _fsencode(e) for e in env_list]

    pid = _posix._raw_fork()
    if pid != 0:
        return pid

    # ---- the child ----------------------------------------------------
    in_exec = False
    in_chdir = False
    try:
        # Close parent ends of pipes when they do not collide with child fds.
        child_keep = set()
        for fd in (p2cread, c2pwrite, errwrite, errpipe_write):
            if fd is not None and fd != -1:
                child_keep.add(fd)
        for fd in (p2cwrite, c2pread, errread, errpipe_read):
            if fd is not None and fd != -1 and fd not in child_keep:
                try:
                    _posix.close(fd)
                except OSError:
                    pass

        # Move errpipe_write out of 0..2 if it happens to sit there.
        if errpipe_write <= 2:
            errpipe_write = _dup_above_2(errpipe_write, {p2cread, c2pwrite, errwrite})

        # Avoid clobbering source fds when swapping standard fds (e.g. 0<->1).
        avoid = {errpipe_write}
        if c2pwrite == 0:
            c2pwrite = _dup_above_2(c2pwrite, avoid | {p2cread, errwrite})
        if errwrite in (0, 1):
            errwrite = _dup_above_2(errwrite, avoid | {p2cread, c2pwrite})

        # Wire standard descriptors 0, 1, 2 (dup2 clears FD_CLOEXEC; when
        # src == dst we explicitly make dst inheritable).
        for src, dst in ((p2cread, 0), (c2pwrite, 1), (errwrite, 2)):
            if src is not None and src != -1:
                if src == dst:
                    _posix.set_inheritable(dst, True)
                else:
                    _posix.dup2(src, dst)

        if cwd_bytes is not None:
            in_chdir = True
            _posix.chdir(cwd_bytes)
            in_chdir = False

        if restore_signals:
            try:
                for _num in _RESTORE_SIGNALS:
                    _sig.signal(_num, _sig.SIG_DFL)
            except Exception:
                pass

        if start_new_session:
            _posix.setsid()

        if process_group is not None and process_group != -1:
            _posix.setpgid(0, process_group)

        if gids is not None:
            _posix.setgroups(gids)
        if gid is not None and gid != -1:
            _posix.setregid(gid, gid)
        if uid is not None and uid != -1:
            _posix.setreuid(uid, uid)

        if umask is not None and umask != -1:
            _posix.umask(umask)

        if preexec_fn is not None:
            try:
                preexec_fn()
            except BaseException:
                _write_error(errpipe_write, "SubprocessError", 0,
                             "Exception occurred in preexec_fn.")
                _posix._exit(255)

        if close_fds:
            keep = set(fds_to_keep or ())
            for fd in keep:
                if fd != errpipe_write:
                    try:
                        _posix.set_inheritable(fd, True)
                    except OSError:
                        pass
            keep.add(errpipe_write)
            _close_inherited(keep, low=3)
        else:
            for fd in (p2cread, c2pwrite, errwrite):
                if fd is not None and fd != -1 and fd > 2 and fd != errpipe_write:
                    if fd not in (fds_to_keep or ()):
                        try:
                            _posix.close(fd)
                        except OSError:
                            pass

        in_exec = True
        last = OSError(2, "No such file or directory")
        for path in exes:
            try:
                if envv is None:
                    _posix.execv(path, argv)
                else:
                    _posix.execve(path, argv, envv)
            except OSError as e:
                last = e
        raise last
    except BaseException as e:
        errno_num = getattr(e, "errno", 0) or 0
        if isinstance(e, OSError) and not in_exec:
            tag = "noexec:chdir" if in_chdir else "noexec"
            _write_error(errpipe_write, "OSError", errno_num, tag)
        else:
            _write_error(errpipe_write, type(e).__name__, errno_num, str(e))
    _posix._exit(255)


def _fspath(s):
    """os.fspath, without importing os."""
    if isinstance(s, (str, bytes)):
        return s
    try:
        f = type(s).__fspath__
    except AttributeError:
        raise TypeError("expected str, bytes or os.PathLike object, not "
                        + type(s).__name__) from None
    p = f(s)
    if isinstance(p, (str, bytes)):
        return p
    raise TypeError("expected %s.__fspath__() to return str or bytes, not %s"
                    % (type(s).__name__, type(p).__name__))


def _fsencode(s):
    s = _fspath(s)
    if isinstance(s, bytes):
        return s
    return s.encode("utf-8", "surrogateescape")
