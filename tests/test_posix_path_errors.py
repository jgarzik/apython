# What the os functions say about an argument that is not a path, not an id,
# or not something the kernel can be handed: the exception, its words, and
# for UnicodeEncodeError the characters it blames.
import grp
import os
import pwd


class P:
    def __init__(self, v):
        self.v = v

    def __fspath__(self):
        if self.v is KeyError:
            raise KeyError("x")
        return self.v


BAD = ["a\0b", b"a\0b", "x\ud800y", "\ud800\ud801z", "\udc80\ud800\udfff\udc81q",
       1.5, None, [], bytearray(b"a"), P(5), P(1.5), P([]), P("a\0"),
       P(KeyError)]


def show(name, f, *args):
    try:
        f(*args)
    except Exception as e:
        where = e.args[2:4] if isinstance(e, UnicodeError) else ""
        text = ascii(str(e))
        if "embedded null" in text:     # reworded within 3.12
            text = "embedded null"
        print(" ", type(e).__name__, text, where)
    else:
        print("  ok")


ONE = [("stat",), ("lstat",), ("open", 0), ("mkdir",), ("rmdir",),
       ("listdir",), ("scandir",), ("chmod", 0), ("chown", -1, -1),
       ("lchown", -1, -1), ("access", 0), ("chdir",), ("chroot",),
       ("readlink",), ("unlink",), ("remove",), ("truncate", 0), ("utime",),
       ("statvfs",), ("pathconf", 0), ("mkfifo",), ("mknod",),
       ("getxattr", "user.x"), ("setxattr", "user.x", b""), ("listxattr",),
       ("removexattr", "user.x"), ("unsetenv",), ("fspath",), ("fsencode",),
       ("memfd_create",)]
for name, *rest in ONE:
    print("--", name)
    f = getattr(os, name)
    for v in BAD:
        if v is None and name in ("listdir", "scandir", "listxattr"):
            continue
        if name == "fspath" and (
                isinstance(v, (str, bytes)) or
                isinstance(v, P) and isinstance(v.v, str)):
            continue
        show(name, f, v, *rest)

for name in "rename", "replace", "link", "symlink", "putenv":
    print("--", name)
    for v in BAD:
        show(name, getattr(os, name), v, "b")
        show(name, getattr(os, name), "a", v)

print("-- open, compile and the user database")
for v in BAD:
    show("open", open, v)
    show("getpwnam", pwd.getpwnam, v)
    show("getgrnam", grp.getgrnam, v)
for v in "a\0b", b"a\0b", bytearray(b"a\0"), "x\ud800y", "\ud800\udc80":
    show("compile", compile, v, "f", "exec")
    show("exec", exec, v)

print("-- ids")


class Index:
    def __index__(self):
        raise KeyError("x")


IDS = ["a", 1.5, None, -2, 1 << 32, 1 << 70, -(1 << 70), Index()]
for name, n in (("setuid", 1), ("setgid", 1), ("seteuid", 1), ("setegid", 1),
                ("setreuid", 2), ("setregid", 2), ("setresuid", 3),
                ("setresgid", 3)):
    print(name)
    for i in range(n):
        for v in IDS:
            args = [-1] * n
            args[i] = v
            show(name, getattr(os, name), *args)
for v in IDS:
    show("chown", os.chown, ".", v, -1)
    show("chown", os.chown, ".", -1, v)
    show("lchown", os.lchown, ".", v, -1)
    show("lchown", os.lchown, ".", -1, v)
    show("fchown", os.fchown, 0, v, -1)
    show("fchown", os.fchown, 0, -1, v)
    show("initgroups", os.initgroups, "root", v)
    show("getgrouplist", os.getgrouplist, "root", v)
show("initgroups", os.initgroups, 5, "a")

print("-- setgroups")
# The list is longer than the first buffer setgroups once grew by hand.
for v in ("a", 5, {1}, {1: 2}, [-2], ["a"], (1.5,), [1 << 70], [0] * 70000,
          [0] * 300 + ["a"], list(range(1000)) + [-2], [Index()]):
    show("setgroups", os.setgroups, v)
