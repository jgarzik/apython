"""sqlite3.Cursor: the ways of fetching rows, and what interrupts them."""
import sqlite3


def show(f, *args):
    try:
        print(f(*args))
    except BaseException as e:
        print(type(e).__name__, e)


con = sqlite3.connect(":memory:")
con.execute("create table t(a)")
con.executemany("insert into t values(?)", [(i,) for i in range(5)])
ALL = "select a from t"

# fetchmany() stops only on reaching the count.
for n in (0, -1, 2, 5, 9):
    print(n, con.execute(ALL).fetchmany(n))
for n in ("a", 2.5, None, 2**40, True):
    show(con.execute(ALL).fetchmany, n)
cur = con.execute(ALL)
cur.arraysize = 3
print(cur.fetchmany(), cur.fetchmany(), cur.fetchmany(), cur.fetchone())
cur = con.execute(ALL)
print(next(cur), cur.fetchone(), cur.fetchmany(1), cur.fetchall(), list(cur))


# The fetch methods do not go through an overridden __next__.
class Over(sqlite3.Cursor):
    def __next__(self):
        return "over"


cur = con.cursor(Over)
cur.execute(ALL)
print(cur.fetchone(), cur.fetchmany(1), cur.fetchall(), next(cur))


class Attr(sqlite3.Cursor):
    row_factory = 5


print(con.cursor(Attr).execute(ALL).fetchall())


# StopIteration from a row factory is not the end of the rows.
def stop(cur, row):
    raise StopIteration(4)


cur = con.cursor()
cur.row_factory = stop
for name in ("fetchone", "fetchall", "fetchmany"):
    cur.execute(ALL)
    show(getattr(cur, name))
cur.row_factory = lambda cur, row: [len(cur.description), *row]
print(cur.execute(ALL).fetchall())

# Text factories, and text that is not UTF-8 in a later row.
BAD = ("select 'abc', x'ff00', 1.5, null union all "
       "select cast(x'c3ff41' as text), 1, 2, 3")
for tf in (str, bytes, lambda b: b.upper()):
    con.text_factory = tf
    print(con.execute(BAD).fetchmany(1))
    show(con.execute(BAD).fetchall)
con.text_factory = str
cur = con.execute(BAD)
for i in range(2):
    show(cur.fetchall)


# A callback that fails, and one that uses the cursor it is called for.
def boom(x):
    raise ValueError


con.create_function("boom", 1, boom)
cur.execute("select case when a < 2 then a else boom(a) end from t")
for i in range(3):
    show(cur.fetchall)

cur.execute(ALL)
cur.close()
for f in (cur.fetchone, cur.fetchall, cur.fetchmany, lambda: next(cur),
          lambda: cur.fetchmany(0)):
    show(f)
cur = con.execute(ALL)
con.close()
show(cur.fetchall)
show(cur.fetchone)
