"""reversed() and a subclass of it, over each kind of argument."""


class R(reversed):
    pass


class Seq:
    def __len__(self):
        return 3

    def __getitem__(self, i):
        return i


class Own:
    def __reversed__(self):
        return iter("own")


class No:
    __reversed__ = None


for arg in ((1, 2), [1, 2], "ab", b"ab", range(3), Seq(), Own(), {1: 2}, {1: 2}.keys(),
            bytearray(b"ab"), memoryview(b"ab"), No(), {1}, 5, iter([])):
    for cls in (reversed, R):
        try:
            it = cls(arg)
            print(type(arg).__name__, type(it).__name__, list(it))
        except Exception as e:
            print(type(arg).__name__, type(e).__name__, e)

for call in (lambda: R(), lambda: R((1,), 2), lambda: R(x=1), lambda: reversed(x=1), lambda: reversed()):
    try:
        print(call())
    except Exception as e:
        print(type(e).__name__, e)
