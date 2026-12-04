"""Stress concurrent finalization (TYPE_FLAG_HAS_DEL) and GC untracking on shared shards.

Reproduces a data race where obj_dealloc's unlocked RMW on PyGC_Head.gc_prev
(setting GC_PREV_MASK_FINALIZED while the dying object is still linked in a GC
shard) raced with another thread unlinking its predecessor under GCS_LOCK,
restoring a stale pointer to the freed predecessor and corrupting both the GC
shard list and the allocator free list.
"""
import gc
import io
import threading


class WithDel:
    def __del__(self):
        pass


class Dummy:
    def m(self):
        pass


def main():
    # Spawn enough threads so multiple threads share every GC shard (ts_tid & 7).
    n_threads = 16
    iters = 4000
    barrier = threading.Barrier(n_threads)
    errors = []

    def worker(tid):
        try:
            d = Dummy()
            barrier.wait()
            for _ in range(iters):
                # Interleave non-__del__ (64B bound method) and __del__ objects
                # (WithDel instance + BytesIO) so neighbors on the same GC shard
                # unlink concurrently with obj_dealloc setting FINALIZED.
                meth = d.m
                obj = WithDel()
                bio = io.BytesIO(b"x")
                del meth
                del obj
                del bio
        except BaseException as exc:
            errors.append(exc)

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(n_threads)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    assert not errors, errors
    gc.collect()
    print("OK")


if __name__ == "__main__":
    main()
