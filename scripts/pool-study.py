#!/usr/bin/env python3
"""Compare a directly primed device with a pool slot made from the same template.

Run from the repository root. The registry and all study devices are temporary.
Data rows go to stdout. For example, python3 scripts/pool-study.py > pool.tsv
"""
import argparse
import csv
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", default=".build/release/leansim")
    parser.add_argument("--model", default="iPhone 18 Pro")
    parser.add_argument("--profile", type=Path, default=Path("profiles/ios-27.3.json"))
    args = parser.parse_args()
    runtime = json.loads(args.profile.read_text())["runtime"]
    device_args = ["--model", args.model, "--runtime", runtime]
    writer = csv.writer(sys.stdout, delimiter="\t")
    writer.writerow(["phase", "seconds_after_return", "footprint_bytes", "processes", "pressure", "per_process_bytes"])
    root = Path.home() / "Library/Application Support/leansim"
    root.mkdir(parents=True, exist_ok=True)
    if shutil.disk_usage(root).free < 10 * 2**30:
        raise RuntimeError("The study needs 10 GiB of disk headroom")

    with tempfile.TemporaryDirectory(dir=root) as state:
        env = dict(os.environ, LEANSIM_STATE_DIR=state)

        def run(*argv):
            start = time.monotonic()
            result = subprocess.check_output([args.cli, *argv, "--json"], env=env, text=True)
            print(argv[0], round(time.monotonic() - start, 2), file=sys.stderr)
            return json.loads(result)

        def measure(device, phase):
            start = time.monotonic()
            for delay in (0, 30, 120):
                time.sleep(max(0, start + delay - time.monotonic()))
                elapsed = time.monotonic() - start
                pressure = int(subprocess.check_output(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"]))
                report = run("memory", device)
                if len(report["processes"]) != report["processCount"] or report["udid"] != device:
                    raise RuntimeError("Incomplete footprint sample")
                rows = sorted((p["name"], p["bytes"]) for p in report["processes"])
                writer.writerow([phase, round(elapsed, 2), report["totalBytes"], len(rows), pressure, json.dumps(rows)])
                sys.stdout.flush()

        before = {d["udid"] for d in run("list")}
        registry = Path(state) / "pool.json"
        try:
            template = run("template", "create", *device_args, "--profile", str(args.profile))
            direct = template["udid"]
            run("boot", direct)
            measure(direct, "direct")
            run("shutdown", direct)
            slot = run("pool", "acquire", *device_args)["udid"]
            run("pool", "release", slot)
            if run("pool", "acquire", *device_args)["udid"] != slot:
                raise RuntimeError("Did not reacquire the same slot")
            measure(slot, "pooled")
            run("shutdown", slot)
            run("boot", slot)
            measure(slot, "reboot")
        finally:
            pool = json.loads(registry.read_text()) if registry.exists() else {}
            for item in pool.get("slots", []) + pool.get("templates", []):
                device = item["udid"]
                if device in before:
                    continue
                subprocess.run(["xcrun", "simctl", "shutdown", device], stderr=subprocess.DEVNULL)
                result = subprocess.run(["xcrun", "simctl", "delete", device])
                if result.returncode:
                    print("Could not remove study device", device, file=sys.stderr)


if __name__ == "__main__":
    main()
