# os.cpu_count() in 3.12 is the number of processors the machine has online
# (sysconf _SC_NPROCESSORS_ONLN), NOT the size of this process's affinity
# mask -- that is os.process_cpu_count(), new in 3.13.  Narrowing the
# affinity mask must therefore leave cpu_count() where it was.
import os

before = os.cpu_count()
mask = os.sched_getaffinity(0)
print("cpu_count is a positive int:", isinstance(before, int) and before >= 1)
print("cpu_count covers the affinity mask:", before >= len(mask))

os.sched_setaffinity(0, {min(mask)})
try:
    print("narrowed mask has one cpu:", len(os.sched_getaffinity(0)) == 1)
    print("cpu_count unchanged by the mask:", os.cpu_count() == before)
finally:
    os.sched_setaffinity(0, mask)
print("mask restored:", os.sched_getaffinity(0) == mask)
