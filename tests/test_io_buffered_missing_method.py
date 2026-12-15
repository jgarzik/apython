"""Verify Buffered* and TextIOWrapper raise AttributeError on missing raw methods."""

import io


class MinimalReadable:
    closed = False

    def readable(self):
        return True

    def readinto(self, b):
        return 0


class MinimalWritable:
    closed = False

    def writable(self):
        return True

    def write(self, b):
        return len(b)


class NoClosedRaw:
    def readable(self):
        return True


class CustomGetAttrRaw:
    closed = False

    def readable(self):
        return True

    def __getattr__(self, name):
        if name == "fileno":
            raise AttributeError("custom missing fileno")
        raise AttributeError(name)


def check_missing(fn):
    try:
        fn()
    except Exception as exc:
        print(type(exc).__name__, exc)
    else:
        print("NO_ERROR")


br = io.BufferedReader(MinimalReadable())
check_missing(br.fileno)
check_missing(br.seekable)
check_missing(br.isatty)
check_missing(lambda: br.seek(0))
check_missing(br.tell)

bw = io.BufferedWriter(MinimalWritable())
check_missing(bw.fileno)
check_missing(bw.isatty)
check_missing(lambda: bw.truncate(0))

check_missing(lambda: io.TextIOWrapper(br))

br_noclosed = io.BufferedReader(NoClosedRaw())
check_missing(lambda: br_noclosed.closed)

br_custom = io.BufferedReader(CustomGetAttrRaw())
check_missing(br_custom.fileno)
