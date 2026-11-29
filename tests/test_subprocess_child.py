# What a forked child does and does not inherit.
#
# _posixsubprocess.fork_exec takes twenty-two arguments and the ones it cannot
# honour matter more than the ones it can: a caller who passed `env=` to keep
# a secret from the child, or `user=` to drop privileges, must not be handed a
# child that quietly did neither.  So the environment is real, close_fds is
# real, and everything to do with credentials raises.
import _posixsubprocess
import posix

print("-- the environment is the caller's, not the parent's")
r, w = posix.pipe()
pid = posix.fork()
if pid == 0:
    posix.close(r)
    posix.dup2(w, 1)
    posix.close(w)
    posix.execve("/bin/sh", ["sh", "-c", "echo ${MARKER:-absent} ${SECRET:-absent}"],
                 {"MARKER": "given", "PATH": "/bin:/usr/bin"})
    posix._exit(1)
posix.close(w)
out = b""
while True:
    chunk = posix.read(r, 4096)
    if not chunk:
        break
    out += chunk
posix.close(r)
posix.waitpid(pid, 0)
print(out.decode().strip())

print()
print("-- close_range shuts what the child should not see")
keep_r, keep_w = posix.pipe()
r, w = posix.pipe()
pid = posix.fork()
if pid == 0:
    posix.close(r)
    posix.dup2(w, 1)
    posix.close(w)
    posix.closerange(3, 1024)
    posix.execv("/bin/sh",
                ["sh", "-c",
                 "if [ -e /proc/self/fd/%d ]; then echo LEAKED; else echo closed; fi"
                 % keep_r])
    posix._exit(1)
posix.close(w)
out = b""
while True:
    chunk = posix.read(r, 4096)
    if not chunk:
        break
    out += chunk
posix.close(r)
posix.waitpid(pid, 0)
posix.close(keep_r)
posix.close(keep_w)
print(out.decode().strip())

print()
print("-- umask and process_group are honoured in the child")
ORDER = ("args", "executable_list", "close_fds", "fds_to_keep", "cwd",
         "env_list", "p2cread", "p2cwrite", "c2pread", "c2pwrite", "errread",
         "errwrite", "errpipe_read", "errpipe_write", "restore_signals",
         "start_new_session", "process_group", "gid", "gids", "uid", "umask",
         "preexec_fn")
BASE = dict(args=["/bin/true"], executable_list=[b"/bin/true"],
            close_fds=False, fds_to_keep=(), cwd=None, env_list=None,
            p2cread=-1, p2cwrite=-1, c2pread=-1, c2pwrite=-1,
            errread=-1, errwrite=-1, errpipe_read=-1, errpipe_write=-1,
            restore_signals=0, start_new_session=0, process_group=-1,
            gid=None, gids=None, uid=None, umask=-1, preexec_fn=None)
ORDER23 = ORDER + ("allow_vfork",)
for label, field, value, cmd in (
    ("umask", "umask", 0o077, "umask"),
    ("process_group", "process_group", 0, "echo ok"),
):
    r, w = posix.pipe()
    er, ew = posix.pipe()
    kw = dict(BASE, allow_vfork=False)
    kw["args"] = [b"sh", b"-c", cmd.encode()]
    kw["executable_list"] = [b"/bin/sh"]
    kw["c2pwrite"] = w
    kw["errpipe_read"] = er
    kw["errpipe_write"] = ew
    kw[field] = value
    pid = _posixsubprocess.fork_exec(*[kw[n] for n in ORDER23])
    posix.close(w)
    posix.close(ew)
    out = b""
    while True:
        chunk = posix.read(r, 4096)
        if not chunk:
            break
        out += chunk
    posix.close(r)
    posix.close(er)
    posix.waitpid(pid, 0)
    print(label, out.decode().strip())

print()
print("-- and the errno the child reports is the errno the caller sees")
# The child writes `<class>:<errno>:<message>` down the error pipe and
# subprocess.py reads the middle field with int(hex_errno, 16).  Writing it in
# decimal is not a smaller mistake than writing the wrong number: EACCES, 13,
# arrived as 19, which is ENODEV.  This drives fork_exec directly, because
# subprocess itself is CPython's Lib/ and not part of this tree.
import errno
import os

path = "/tmp/apython-noexec-probe"
with open(path, "w") as fh:
    fh.write("#!/bin/sh\nexit 0\n")
os.chmod(path, 0o644)

# CPython's fork_exec takes a twenty-third argument, allow_vfork; ours gives
# it a default, so passing it positionally satisfies both.
ORDER23 = ORDER + ("allow_vfork",)

for target, want in ((path, errno.EACCES),
                     ("/tmp/apython-no-such-file-probe", errno.ENOENT)):
    r, w = posix.pipe()
    kw = dict(BASE, allow_vfork=False)
    kw["args"] = [target]
    kw["executable_list"] = [target.encode()]
    kw["errpipe_read"] = r
    kw["errpipe_write"] = w
    pid = _posixsubprocess.fork_exec(*[kw[n] for n in ORDER23])
    posix.close(w)
    blob = b""
    while True:
        chunk = posix.read(r, 4096)
        if not chunk:
            break
        blob += chunk
    posix.close(r)
    posix.waitpid(pid, 0)
    # The class name is not compared: CPython's child writes OSError and
    # this one writes the subclass it actually raised, and subprocess.py
    # picks the class from the errno regardless.
    _name, hex_errno, _rest = blob.split(b":", 2)
    got = int(hex_errno, 16)
    print("%-14s %s %s" % (errno.errorcode[want], got == want,
                           errno.errorcode.get(got)))
os.unlink(path)
