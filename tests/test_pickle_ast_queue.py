# What an ast node and a SimpleQueue say to pickle and copy, and the order in
# which a new module's namespace is filled.
import ast
import copy
import pickle
import types
import _queue

n = ast.parse("x = f(1)", "f").body[0]
bare = ast.Name("a")
bare.extra = 5
print(bare.__reduce__(), bare.__reduce_ex__(2)[:2])
for p in range(pickle.HIGHEST_PROTOCOL + 1):
    back = pickle.loads(pickle.dumps(n, p))
    print(p, ast.dump(back, include_attributes=True))
    print(p, pickle.loads(pickle.dumps(bare, p)).__dict__)
print(ast.dump(copy.deepcopy(n)), copy.copy(n).value is n.value)


class Q(_queue.SimpleQueue):
    pass


for q, first in ((_queue.SimpleQueue(), 0), (Q(), 2)):
    for f in (copy.copy, copy.deepcopy, *(lambda o, p=p: pickle.dumps(o, p) for p in range(first, 5))):
        try:
            print(f(q))
        except TypeError as e:
            print(e)
print(list(vars(types.ModuleType("m"))))
