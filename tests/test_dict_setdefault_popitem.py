# setdefault() after popitem(): popitem() leaves its slot marked deleted, and a
# table with no slot left that was never used has nothing to end a search at.
for grow in (3, 5, 40, 1000):
    d = {}
    for i in range(grow):
        d.setdefault(i, -i)
        assert d.popitem() == (i, -i)
    print(grow, d, d.get(grow + 1), d.setdefault("k", "v"), d)
    d = dict.fromkeys(range(grow))
    for i in range(grow, 4 * grow):
        d.popitem()
        d.setdefault(str(i), i)
    print(len(d), list(d)[-1], "absent" in d)
