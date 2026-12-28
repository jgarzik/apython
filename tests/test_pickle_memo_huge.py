# A memo index far past everything stored grows the table, as CPython
# allocates it; an index whose byte size would wrap the word is a
# catchable MemoryError, not a segfault or a fatal allocation.
import pickle
import resource
resource.setrlimit(resource.RLIMIT_AS, (3 * 1024**3, resource.getrlimit(resource.RLIMIT_AS)[1]))

print(pickle.loads(b"I42\np1000000\n."))
for data in (b"Np1152921504606846976\n.", b"I42\np2147483648\n."):
    try:
        pickle.loads(data)
    except MemoryError:
        print("MemoryError")
    else:
        print("no error")
