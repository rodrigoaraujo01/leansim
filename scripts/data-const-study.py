#!/usr/bin/env python3
"""Measure a leased, booted slot. The launches mode restarts Settings and the supplied app."""
import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def run(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


def footprint(pids):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "report.json"
        targets = [arg for pid in pids for arg in ("-p", str(pid))]
        run("footprint", "-f", "bytes", "--swapped", "-j", path, *targets)
        report = json.loads(path.read_text())
    rows = report["processes"]
    if report["bytes per unit"] != 1 or {p["pid"] for p in rows} != set(pids):
        raise RuntimeError("Incomplete footprint sample. Retry after the device settles.")
    return rows


def sizes(p):
    c = p["categories"].get("__DATA_CONST", {})
    return [p["auxiliary"]["phys_footprint"], c.get("dirty", 0), c.get("swapped", 0),
            c.get("regions", 0)]


def idle(device, out):
    memory = json.loads(run(".build/debug/leansim", "memory", device, "--json"))
    pids = [p["pid"] for p in memory["processes"]]
    if len(pids) != memory["processCount"]:
        raise RuntimeError("Process list changed. Retry after the device settles.")
    rows = footprint(pids)
    out.writerow(["process", *columns])
    for p in sorted(rows, key=lambda row: -sizes(row)[0]):
        out.writerow([p["name"], *sizes(p)])


def copies():
    return int(run("sysctl", "-n", "vm.copied_on_read"))


def launches(device, app, out, seconds):
    settings = "com.apple.Preferences"
    conditions = [("idle", {}), (settings, {}), (app, {}),
                  (settings, {"DYLD_PAGEIN_LINKING": "0"}),
                  (settings, {"DYLD_PAGEIN_LINKING": "2"})]
    out.writerow(["trial", "target", "pagein", "elapsed_ms", "host_copied_pages", *columns])
    for trial in range(1, 4):
        for target, flags in (conditions if trial % 2 else reversed(conditions)):
            if target != "idle":
                subprocess.run(["xcrun", "simctl", "terminate", device, target], capture_output=True)
            time.sleep(1)
            start = time.monotonic()
            before = copies()
            if target != "idle":
                env = {k: v for k, v in os.environ.items() if not k.startswith("SIMCTL_CHILD_")}
                env.update({"SIMCTL_CHILD_" + k: v for k, v in flags.items()})
                pid = int(run("xcrun", "simctl", "launch", device, target, env=env).split()[-1])
            time.sleep(max(0, seconds - (time.monotonic() - start)))
            delta = copies() - before
            elapsed = round((time.monotonic() - start) * 1000)
            sample = sizes(footprint([pid])[0]) if target != "idle" else ["NA"] * len(columns)
            out.writerow([trial, target, flags.get("DYLD_PAGEIN_LINKING", "default"),
                          elapsed, delta, *sample])
            sys.stdout.flush()


columns = ["phys_footprint_bytes", "const_dirty_bytes", "const_swapped_bytes", "const_regions"]
if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", help="UDID of your booted slot")
    parser.add_argument("--launches", metavar="BUNDLE", help="restart Settings and this installed app")
    parser.add_argument("--seconds", type=int, choices=[1, 2, 4], default=4,
                        help="length of each launch or idle window")
    args = parser.parse_args()
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    if args.launches:
        launches(args.device, args.launches, writer, args.seconds)
    else:
        idle(args.device, writer)
