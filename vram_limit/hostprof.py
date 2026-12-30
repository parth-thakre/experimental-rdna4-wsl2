"""WSL_HOST_PROF=1: sample what the server's Python threads are doing, and CPU time per native thread. Reports every
~20 s of busy generation. A tool for finding stalls, not for benchmarking: sampling costs some speed."""
import collections
import os
import sys
import threading
import time


def _threads():
    out = {}
    for tid in os.listdir("/proc/self/task"):
        try:
            s = open(f"/proc/self/task/{tid}/stat").read()
            name, f = s[s.index("(") + 1:s.rindex(")")], s[s.rindex(")") + 2:].split()
            st = open(f"/proc/self/task/{tid}/schedstat").read().split()
            out[tid] = (name, int(f[9]), int(st[0]) / 1e6, int(st[1]) / 1e6)     # name, major faults, ms on CPU, ms waiting for a CPU
        except (OSError, ValueError, IndexError):
            pass
    return out


def _run():
    me = threading.get_ident()
    stacks, n, t0, before = collections.Counter(), 0, time.time(), _threads()
    while True:
        time.sleep(0.002)
        for ident, frame in sys._current_frames().items():
            if ident == me:
                continue
            path, f = [], frame
            while f is not None:
                path.append(f"{os.path.basename(f.f_code.co_filename)}:{f.f_code.co_name}:{f.f_lineno}")
                f = f.f_back
            if any("iterate" in p for p in path):
                stacks[" < ".join(path[:7])] += 1
                n += 1
        if n >= 5000:
            wall = (time.time() - t0) * 1000
            print(f" == hostprof: {n} samples in {wall / 1000:.1f} s", flush=True)
            for s, c in stacks.most_common(22):
                print(f" == {100 * c / n:5.1f}%  {s}", flush=True)
            now = _threads()
            d = [(v[0], tid, v[1] - before.get(tid, v)[1], v[2] - before.get(tid, v)[2], v[3] - before.get(tid, v)[3]) for tid, v in now.items()]
            for name, tid, flt, run, wait in sorted(d, key=lambda x: -(x[3] + x[4]))[:12]:
                print(f" == thread {name} {tid}: {100 * run / wall:.1f}% on CPU, {100 * wait / wall:.1f}% waiting for a CPU, {flt} major faults", flush=True)
            stacks.clear(); n = 0; t0 = time.time(); before = now


def start():
    threading.Thread(target=_run, name="hostprof", daemon=True).start()
