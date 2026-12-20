"""One OrderedDict, its iterators and its __dict__ used from several threads."""
import threading
from collections import OrderedDict

ROUNDS = 3000
unexpected = []


def run(*workers):
    def guard(work):
        try:
            work()
        except BaseException as exc:
            unexpected.append(repr(exc))

    threads = [threading.Thread(target=guard, args=(w,)) for w in workers]
    for t in threads:
        t.start()
    for t in threads:
        t.join()


def compare_while_changed():
    left = OrderedDict((str(i), i) for i in range(8))
    right = OrderedDict(left)

    def change(od):
        def work():
            for i in range(ROUNDS):
                od["x"] = i
                od.move_to_end("3")
                od.pop("x", None)
        return work

    def compare():
        for _ in range(ROUNDS):
            try:
                left == right
            except RuntimeError:
                pass

    run(change(left), change(right), compare, compare)


def share_an_iterator():
    for _ in range(ROUNDS // 10):
        it = [iter(OrderedDict.fromkeys(range(20)))]

        def drain():
            for _ in it[0]:
                pass

        run(drain, drain, drain)


def share_a_dict():
    od = OrderedDict()

    def read():
        for _ in range(ROUNDS):
            od.__dict__.get("a")

    def write():
        for i in range(ROUNDS):
            od.__dict__ = {"a": i}

    run(read, read, write, write)


compare_while_changed()
share_an_iterator()
share_a_dict()
print("unexpected:", unexpected)
