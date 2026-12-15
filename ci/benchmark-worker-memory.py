#!/usr/bin/env python3
"""Benchmark only: memory and time of parallel checkout, per process (Windows and Linux).

Each run is `git -c checkout.workers=N -c checkout.thresholdForParallelism=0 worktree add --detach`
of a bare repository. Arms are (build, config, workers), run in a randomized order every round.

Windows: the run is placed in a Job Object, which reports the peak commit charge of all processes
together (PeakJobMemoryUsed). Git for Windows also emits each process's peak commit at exit
(trace2 "windows/memory"), so the main process and every checkout--worker are reported too.

Linux: /proc is sampled every 2 ms for all processes of the run's session. Memory is RssAnon
(anonymous resident memory, i.e. heap and buffers, not the mmapped packs or the page cache);
the peak of the sum and each process's peak are reported. Spikes shorter than a sample can be
missed.

usage: benchmark-worker-memory.py --repo DIR --ref REF --git LABEL=DIR [--git ...]
           [--config LABEL=k=v;k=v] [--workers 1,4,8] [--skip LABEL:WORKERS ...]
           [--rounds 5] --wt-root DIR --out FILE.jsonl
"""
import argparse
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile
import threading
import time

WINDOWS = sys.platform == "win32"

if WINDOWS:
    import ctypes
    from ctypes import wintypes

    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    ntdll = ctypes.WinDLL("ntdll")

    class IO_COUNTERS(ctypes.Structure):
        _fields_ = [(n, ctypes.c_ulonglong) for n in ("R", "W", "O", "RB", "WB", "OB")]

    class BASIC_LIMIT(ctypes.Structure):
        _fields_ = [("PerProcessUserTimeLimit", ctypes.c_longlong), ("PerJobUserTimeLimit", ctypes.c_longlong),
                    ("LimitFlags", wintypes.DWORD), ("MinimumWorkingSetSize", ctypes.c_size_t),
                    ("MaximumWorkingSetSize", ctypes.c_size_t), ("ActiveProcessLimit", wintypes.DWORD),
                    ("Affinity", ctypes.c_size_t), ("PriorityClass", wintypes.DWORD),
                    ("SchedulingClass", wintypes.DWORD)]

    class EXT_LIMIT(ctypes.Structure):
        _fields_ = [("Basic", BASIC_LIMIT), ("Io", IO_COUNTERS), ("ProcessMemoryLimit", ctypes.c_size_t),
                    ("JobMemoryLimit", ctypes.c_size_t), ("PeakProcessMemoryUsed", ctypes.c_size_t),
                    ("PeakJobMemoryUsed", ctypes.c_size_t)]


def git_exe(d):
    return os.path.join(d, "git.exe" if WINDOWS else "git")


GLOBAL_CONFIG = os.path.join(tempfile.gettempdir(), "benchmark-worker-memory.gitconfig")
with open(GLOBAL_CONFIG, "w") as f:
    # Git for Windows' installer defaults, so that every build sees the same settings.
    f.write("[gc]\n\tauto = 0\n")
    if WINDOWS:
        f.write("[core]\n\tautocrlf = true\n\tfscache = true\n\tlongpaths = true\n\tsymlinks = false\n")


def env_for(d, tdir):
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env["GIT_EXEC_PATH"] = d
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = GLOBAL_CONFIG
    env["PATH"] = d + os.pathsep + env.get("PATH", "")
    if tdir:
        env["GIT_TRACE2_EVENT"] = tdir
        env["GIT_TRACE2_EVENT_NESTING"] = "10"
    return env


def parse_traces(tdir):
    procs = []
    for name in sorted(os.listdir(tdir)):
        p = {"cmd": None, "peak_mb": None}
        with open(os.path.join(tdir, name), encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if ev.get("event") == "cmd_name":
                    p["cmd"] = ev.get("name")
                elif ev.get("event") == "data" and ev.get("category") == "pccalib":
                    p.setdefault("calib", {})[ev["key"]] = int(ev["value"])
                elif ev.get("event") == "data_json" and ev.get("key") == "windows/memory":
                    p["peak_mb"] = round(ev["value"]["PeakPagefileUsage"] / 2**20, 2)
        procs.append(p)
    return procs


def run_windows(argv, cwd, env):
    job = k32.CreateJobObjectW(None, None)
    t0 = time.perf_counter()
    p = subprocess.Popen(argv, cwd=cwd, env=env, creationflags=0x4, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        if not k32.AssignProcessToJobObject(job, wintypes.HANDLE(int(p._handle))):
            raise ctypes.WinError(ctypes.get_last_error())
        ntdll.NtResumeProcess(wintypes.HANDLE(int(p._handle)))
        _, err = p.communicate()
        secs = time.perf_counter() - t0
        ext = EXT_LIMIT()
        k32.QueryInformationJobObject(job, 9, ctypes.byref(ext), ctypes.sizeof(ext), None)
    finally:
        k32.CloseHandle(job)
    if p.returncode:
        raise SystemExit("rc=%d: %s" % (p.returncode, err.decode(errors="replace")[-400:]))
    return secs, round(ext.PeakJobMemoryUsed / 2**20, 1)


def session_pids(sid):
    out = []
    for d in os.listdir("/proc"):
        if d.isdigit():
            try:
                with open("/proc/%s/stat" % d, "rb") as f:
                    if int(f.read().rsplit(b")", 1)[1].split()[3]) == sid:
                        out.append(int(d))
            except (OSError, IndexError, ValueError):
                pass
    return out


def rss_anon_kb(pid):
    try:
        with open("/proc/%d/status" % pid, "rb") as f:
            for line in f:
                if line.startswith(b"RssAnon:"):
                    return int(line.split()[1])
    except OSError:
        pass
    return None


def run_linux(argv, cwd, env):
    per, peak = {}, [0]
    stop = threading.Event()
    t0 = time.perf_counter()
    p = subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                         start_new_session=True)

    def sample():
        while not stop.is_set():
            s = 0
            for pid in session_pids(p.pid):
                kb = rss_anon_kb(pid)
                if kb is None:
                    continue
                s += kb
                if pid not in per:
                    try:
                        with open("/proc/%d/cmdline" % pid, "rb") as f:
                            cmd = f.read().replace(b"\0", b" ").decode(errors="replace")
                    except OSError:
                        cmd = ""
                    per[pid] = {"cmd": "checkout--worker" if "checkout--worker" in cmd else "other", "peak_kb": 0}
                per[pid]["peak_kb"] = max(per[pid]["peak_kb"], kb)
            peak[0] = max(peak[0], s)
            time.sleep(0.002)

    th = threading.Thread(target=sample, daemon=True)
    th.start()
    _, err = p.communicate()
    secs = time.perf_counter() - t0
    stop.set()
    th.join()
    if p.returncode:
        raise SystemExit("rc=%d: %s" % (p.returncode, err.decode(errors="replace")[-400:]))
    procs = [{"cmd": e["cmd"], "peak_mb": round(e["peak_kb"] / 1024, 2)} for e in per.values()]
    return secs, round(peak[0] / 1024, 1), procs


def one_run(d, repo, ref, wt, workers, configs):
    extra_env = dict(c[4:].split("=", 1) for c in configs if c.startswith("env:"))
    configs = [c for c in configs if not c.startswith("env:")]
    subprocess.run([git_exe(d), "worktree", "prune"], cwd=repo, env=env_for(d, None))
    if os.path.exists(wt):
        shutil.rmtree(wt, ignore_errors=True)
    argv = [git_exe(d), "-c", "checkout.workers=%d" % workers, "-c", "checkout.thresholdForParallelism=0"]
    for c in configs:
        argv += ["-c", c]
    argv += ["worktree", "add", "--detach", wt, ref]
    tdir = tempfile.mkdtemp(prefix="wm-")
    env = env_for(d, tdir)
    env.update(extra_env)
    try:
        if WINDOWS:
            secs, total = run_windows(argv, repo, env)
            procs = parse_traces(tdir)
        else:
            secs, total, procs = run_linux(argv, repo, env)
            calib = [p.get("calib") for p in parse_traces(tdir) if p.get("calib")]
            if calib:
                procs.append({"cmd": "calib", "peak_mb": None, "calib": calib[0]})
    finally:
        shutil.rmtree(tdir, ignore_errors=True)
    subprocess.run([git_exe(d), "worktree", "remove", "--force", wt], cwd=repo, env=env_for(d, None),
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wk = sorted(p["peak_mb"] or 0 for p in procs if p["cmd"] == "checkout--worker")
    main = max([p["peak_mb"] or 0 for p in procs if p["cmd"] not in ("checkout--worker", "calib")] or [0])
    calib = next((p["calib"] for p in procs if p.get("calib")), None)
    return {"seconds": round(secs, 3), "peak_total_mb": total, "main_peak_mb": main, "worker_peak_mb": wk,
            "calib": calib}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--ref", required=True)
    ap.add_argument("--git", action="append", required=True)
    ap.add_argument("--config", action="append", default=[])
    ap.add_argument("--workers", default="1,4,8")
    ap.add_argument("--skip", action="append", default=[], help="CONFIG:WORKERS arms to leave out")
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--wt-root", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--label", default="")
    a = ap.parse_args()
    gits = dict(g.split("=", 1) for g in a.git)
    configs = {"default": []}
    for c in a.config:
        label, _, kvs = c.partition("=")
        configs[label] = [kv for kv in kvs.split(";") if kv]
    workers = [int(w) for w in a.workers.split(",")]
    arms = [(g, c, w) for g in gits for c in configs for w in workers if "%s:%d" % (c, w) not in a.skip]
    wt = os.path.join(a.wt_root, "wt")
    os.makedirs(a.wt_root, exist_ok=True)
    for g, d in gits.items():
        print(g, subprocess.run([git_exe(d), "version"], capture_output=True, text=True, env=env_for(d, None)).stdout.strip())
    for g, c, w in arms:  # warm-up
        one_run(gits[g], a.repo, a.ref, wt, w, configs[c])
        break
    with open(a.out, "a") as out:
        for rnd in range(a.rounds):
            order = arms[:]
            random.shuffle(order)
            for g, c, w in order:
                row = one_run(gits[g], a.repo, a.ref, wt, w, configs[c])
                row.update(label=a.label, git=g, config=c, workers=w, round=rnd)
                out.write(json.dumps(row) + "\n")
                out.flush()
                print("%s r%d %-6s %-8s w=%d %7.2f s total %7.1f MB main %6.1f workers %s" % (
                    a.label, rnd, g, c, w, row["seconds"], row["peak_total_mb"], row["main_peak_mb"],
                    row["worker_peak_mb"]), flush=True)


if __name__ == "__main__":
    main()
