"""One csv reader and one writer used from several threads at once."""
import csv
import threading

unexpected = []
LINES = ['plain,"quoted ""text""",\u20ac%d,last\n' % i for i in range(400)]


def run(work):
    def guard():
        try:
            work()
        except BaseException as exc:
            unexpected.append(repr(exc))

    threads = [threading.Thread(target=guard) for _ in range(4)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()


class Sink:
    def write(self, text):
        if not text.startswith('a,"b,c",') or not text.endswith("\r\n"):
            unexpected.append(text)
        return len(text)


for _ in range(25):
    reader = csv.reader(LINES)

    def read():
        for row in reader:
            if len(row) != 4 or row[1] != 'quoted "text"' or row[3] != "last":
                unexpected.append(row)

    writer = csv.writer(Sink())

    def write():
        for i in range(400):
            writer.writerow(["a", "b,c", i])

    run(read)
    run(write)
print("unexpected:", unexpected[:3])
