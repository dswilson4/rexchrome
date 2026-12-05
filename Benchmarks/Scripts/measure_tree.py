#!/usr/bin/env python3
"""
Reproducible macOS process-tree memory & CPU measurement for RexWeb (WebKit)
and RexChrome (native CEF).

Uses macOS `/usr/bin/footprint` for deduplicated physical footprint accounting
across parent + subprocesses/XPC services, and `ps` CPU-time deltas for accurate
average CPU% over a sampling window.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time


def run(cmd):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return p.returncode, p.stdout, p.stderr


def find_webkit_pids(app_name="RexWeb", bundle_id="dev.coey.rexweb"):
    rc, out, _ = run(["pgrep", "-x", app_name])
    host_pids = [int(x) for x in out.split() if x.isdigit()]
    if not host_pids:
        return []
    pids = list(host_pids)
    # Find direct child processes (e.g., `rex events`)
    rc, ps_out, _ = run(["ps", "-Ao", "pid=,ppid="])
    for line in ps_out.splitlines():
        parts = line.split()
        if len(parts) == 2 and int(parts[1]) in host_pids:
            pids.append(int(parts[0]))
    # Find WebKit XPC processes owned by this bundle_id via lsof
    rc, wk_out, _ = run(["pgrep", "-f", "com.apple.WebKit\\.(WebContent|GPU|Networking)"])
    for tok in wk_out.split():
        if not tok.isdigit():
            continue
        pid = int(tok)
        _, lout, _ = run(["lsof", "-p", str(pid)])
        if bundle_id in lout:
            pids.append(pid)
    return sorted(set(pids))


def find_tree_from_root_pid(root_pid, webkit_bundle_id=None):
    _, ps_out, _ = run(["ps", "-Ao", "pid=,ppid="])
    children = {}
    alive = set()
    for line in ps_out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            p, pp = int(parts[0]), int(parts[1])
            alive.add(p)
            children.setdefault(pp, []).append(p)
    if root_pid not in alive:
        return []
    pids = set()
    stack = [root_pid]
    while stack:
        cur = stack.pop()
        if cur in pids:
            continue
        pids.add(cur)
        stack.extend(children.get(cur, []))
    if webkit_bundle_id:
        _, wk_out, _ = run(["pgrep", "-f", "com.apple.WebKit\\.(WebContent|GPU|Networking)"])
        for tok in wk_out.split():
            if not tok.isdigit():
                continue
            pid = int(tok)
            _, lout, _ = run(["lsof", "-p", str(pid)])
            if webkit_bundle_id in lout:
                pids.add(pid)
    return sorted(pids)


def find_app_tree_pids(bundle_substr):
    rc, out, _ = run(["ps", "-Ao", "pid=,args="])
    pids = []
    for line in out.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) < 2:
            continue
        pid_str, args = parts
        if bundle_substr in args and "measure_tree.py" not in args:
            if pid_str.isdigit():
                pids.append(int(pid_str))
    # Also include direct children (e.g. `rex events`)
    if pids:
        pid_set = set(pids)
        _, pp_out, _ = run(["ps", "-Ao", "pid=,ppid="])
        for line in pp_out.splitlines():
            parts = line.split()
            if len(parts) == 2 and int(parts[1]) in pid_set:
                pid_set.add(int(parts[0]))
        pids = sorted(pid_set)
    return pids


def parse_ps_cputime(val):
    # Format: [DD-]HH:MM:SS.xx or MM:SS.xx
    days = 0
    if "-" in val:
        d, val = val.split("-", 1)
        days = int(d)
    parts = val.split(":")
    if len(parts) == 3:
        h, m, s = int(parts[0]), int(parts[1]), float(parts[2])
    elif len(parts) == 2:
        h, m, s = 0, int(parts[0]), float(parts[1])
    else:
        return 0.0
    return days * 86400 + h * 3600 + m * 60 + s


def sample_cpu(pids, window_sec):
    if not pids:
        return {}, 0.0
    pid_arg = ",".join(str(p) for p in pids)

    def read_times():
        _, out, _ = run(["ps", "-o", "pid=,time=,comm=", "-p", pid_arg])
        res = {}
        for line in out.splitlines():
            parts = line.strip().split(None, 2)
            if len(parts) >= 2 and parts[0].isdigit():
                res[int(parts[0])] = (parse_ps_cputime(parts[1]), parts[2] if len(parts) > 2 else "")
        return res

    t0 = time.monotonic()
    s0 = read_times()
    time.sleep(window_sec)
    t1 = time.monotonic()
    s1 = read_times()
    dt = max(t1 - t0, 0.001)
    per_pid = {}
    total_pct = 0.0
    for pid, (c1, comm) in s1.items():
        c0 = s0.get(pid, (c1, comm))[0]
        pct = max(0.0, (c1 - c0) / dt * 100.0)
        per_pid[pid] = round(pct, 2)
        total_pct += pct
    return per_pid, round(total_pct, 2)


def measure_footprint(pids):
    if not pids:
        return {"processes": [], "summary_bytes": 0}
    cmd = ["footprint", "--noCategories", "-f", "bytes"]
    for p in pids:
        cmd += ["-p", str(p)]
    with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
        jpath = tf.name
    try:
        rc, out, err = run(cmd + ["-j", jpath])
        if rc == 0 and os.path.exists(jpath) and os.path.getsize(jpath) > 0:
            with open(jpath) as f:
                data = json.load(f)
            procs = []
            for p in data.get("processes", []):
                procs.append({
                    "pid": p.get("pid"),
                    "name": p.get("name"),
                    "footprint_bytes": p.get("footprint", 0),
                    "peak_bytes": p.get("auxiliary", {}).get("phys_footprint_peak", 0),
                })
            return {
                "processes": procs,
                "summary_bytes": data.get("summary", {}).get("footprint", sum(x["footprint_bytes"] for x in procs)),
            }
        # Fallback: parse text output
        rc, out, _ = run(cmd)
        procs = []
        summary = 0
        cur = None
        for line in out.splitlines():
            m = re.match(r"^(.+?)\s+\[(\d+)\]:.*Footprint:\s+(\d+)\s+B", line)
            if m:
                cur = {
                    "name": m.group(1).strip(),
                    "pid": int(m.group(2)),
                    "footprint_bytes": int(m.group(3)),
                    "peak_bytes": 0,
                }
                procs.append(cur)
            elif cur and "phys_footprint_peak:" in line:
                mp = re.search(r"phys_footprint_peak:\s+(\d+)\s+B", line)
                if mp:
                    cur["peak_bytes"] = int(mp.group(1))
            elif line.startswith("Summary Footprint:"):
                ms = re.search(r"Summary Footprint:\s+(\d+)\s+B", line)
                if ms:
                    summary = int(ms.group(1))
        if summary == 0:
            summary = sum(p["footprint_bytes"] for p in procs)
        return {"processes": procs, "summary_bytes": summary}
    finally:
        if os.path.exists(jpath):
            os.unlink(jpath)


def system_metadata():
    _, cpu, _ = run(["sysctl", "-n", "machdep.cpu.brand_string"])
    _, ver, _ = run(["sw_vers", "-productVersion"])
    _, bld, _ = run(["sw_vers", "-buildVersion"])
    _, rex_v, _ = run(["rex", "version"])
    return {
        "cpu": cpu.strip(),
        "macos_version": ver.strip(),
        "macos_build": bld.strip(),
        "rex_version": rex_v.splitlines()[0].strip() if rex_v else "",
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["webkit", "app", "pid"], required=True)
    ap.add_argument("--match", default="RexChrome.app", help="Bundle substring for --mode app")
    ap.add_argument("--root-pid", type=int, default=0, help="Root PID for --mode pid")
    ap.add_argument("--webkit-bundle-id", default="", help="Optional bundle id to include WebKit XPC helpers")
    ap.add_argument("--cpu-window", type=float, default=3.0)
    ap.add_argument("--label", default="")
    args = ap.parse_args()

    if args.mode == "webkit":
        pids = find_webkit_pids()
    elif args.mode == "pid":
        pids = find_tree_from_root_pid(args.root_pid, args.webkit_bundle_id or None)
    else:
        pids = find_app_tree_pids(args.match)

    if not pids:
        print(json.dumps({"error": "no matching processes found", "mode": args.mode, "match": args.match}))
        sys.exit(1)

    fp = measure_footprint(pids)
    cpu_per_pid, total_cpu = sample_cpu(pids, args.cpu_window)
    for p in fp["processes"]:
        p["cpu_pct"] = cpu_per_pid.get(p["pid"], 0.0)
        p["footprint_mb"] = round(p["footprint_bytes"] / (1024 * 1024), 2)
        p["peak_mb"] = round(p["peak_bytes"] / (1024 * 1024), 2)

    out = {
        "label": args.label,
        "mode": args.mode,
        "process_count": len(fp["processes"]),
        "summary_footprint_mb": round(fp["summary_bytes"] / (1024 * 1024), 2),
        "total_cpu_pct": total_cpu,
        "processes": fp["processes"],
        "system": system_metadata(),
    }
    print(json.dumps(out, indent=2))


if __name__ == "__main__":
    main()
