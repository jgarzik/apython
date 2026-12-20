# What a pickle says of a number line that does not hold a number: the base
# that was read, at most 200 characters, and bytes that are not UTF-8.
import io
import pickle

LINES = [
    b'Lzz', b'LzzL', b'L-zL', b'L+zL', b'L 1_', b'L\t0x1g', b'L0x1g', b'L-0X',
    b'L0o9', b'L0O9L', b'L0b3', b'L0B3', b'L09', b'L0', b'L0x1fL', b'L-0b101L',
    b'L', b'L1\x002', b'L0z', b'L\xffl', b'L\xc3\xa9', b'L\xc3', b"L'", b'L"',
    b'L' + b'a' * 198, b'L' + b'a' * 199, b'L' + b'a' * 300,
    b'L' + b'\xc3\xa9' * 99, b'L' + b'\xc3\xa9' * 150, b'L' + b'\x01' * 90,
    b'L0x' + b'z' * 300, b'La' + b'\xc3\xa9' * 150,
    b'Izz', b'I\xe7', b'I0xg',
    b'Fzz', b'F', b'F\xe9\xff', b'F\xc3\xa9', b'F\xc3\xa9\xff', b'F' + b'a' * 300,
    b'F' + b'a' * 199 + b'\xc3\xa9', b'F\xed\xa0\x80', b'F1e999', b'F-\xff',
    b'gzz', b'g\xffq', b'g0x1', b'pzz', b'p\xff', b'g' + b'b' * 300,
]


def show(data):
    try:
        print(data[:12], len(data), ascii(pickle.loads(data + b'\n.')))
    except Exception as e:
        print(data[:12], len(data), type(e).__name__, ascii(str(e)))


for line in LINES:
    show(line)


# A length no bytes can have is refused before memory is asked for; and what a
# file's readinto() returns has to be an int, not something like one.
def outcome(f):
    try:
        return f()
    except Exception as e:
        return type(e).__name__, str(e)


for n in (2**63 - 1, 2**63 - 33, 2**63 - 34, 2**62, 2**63, 2**64 - 1):
    data = b"\x8e" + n.to_bytes(8, "little") + b"abc."
    print("BINBYTES8", n, outcome(lambda: pickle.loads(data)))


class Five:
    def __index__(self):
        return 5


class Answers:
    def __init__(self, answer):
        self.f = io.BytesIO(b"\x8e" + (70000).to_bytes(8, "little")
                            + b"q" * 70000 + b".")
        self.read = self.f.read
        self.readline = self.f.readline
        self.answer = answer

    def readinto(self, b):
        self.f.readinto(b)
        return self.answer


for answer in (None, Five(), "a", 1.5, True, -1, 2**70, 69999, 70000):
    print("readinto", type(answer).__name__,
          outcome(lambda: len(pickle.load(Answers(answer)))))
