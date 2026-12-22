#!/usr/bin/env python3
"""Measure paired stock and lean warm boots per model. Run from the repo root after swift build."""
import argparse
import csv
import json
from pathlib import Path
import shutil
import subprocess
import sys
import time
import uuid

MODELS = ["iPhone 17e", "iPhone 18 Pro Max", "iPhone SE (3rd generation)", "iPhone Air", "iPhone 18 Pro"]
PROFILE = Path("profiles/ios-27.3.json")
CLI = ".build/debug/leansim"


def log(*args):
    print(time.strftime("%H:%M:%S"), *args, file=sys.stderr, flush=True)


def pressure():
    return int(subprocess.check_output(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"]))


def check_host():
    if pressure() >= 4 or shutil.disk_usage(Path.home()).free < 2 * 2**30:
        raise RuntimeError("Critical memory pressure or less than 2 GiB free on the home volume")


def wait_until(deadline):
    while time.monotonic() < deadline:
        check_host()
        time.sleep(max(0, min(3, deadline - time.monotonic())))


def rss_bytes(processes):
    # ps reports KiB and includes shared file-backed pages for every mapping.
    pids = {int(row["pid"]) for row in processes}
    listing = subprocess.check_output(["ps", "-o", "pid=,rss=", "-p",
                                       ",".join(map(str, sorted(pids)))], text=True)
    values = {int(pid): int(kib) for pid, kib in (line.split() for line in listing.splitlines())}
    if values.keys() != pids:
        raise RuntimeError("Process tree changed while sampling RSS")
    return sum(values.values()) * 1024


def sim(*args):
    with subprocess.Popen([CLI, *args], stdout=subprocess.PIPE, text=True) as proc:
        while True:
            try:
                output, _ = proc.communicate(timeout=3)
                break
            except subprocess.TimeoutExpired:
                if args[0] == "create":
                    continue  # Get the new UDID before any cleanup is needed.
                try:
                    check_host()
                except Exception:
                    proc.terminate()
                    raise
        if proc.returncode:
            raise RuntimeError(f"{args[0]} failed with exit code {proc.returncode}")
        return output.strip()


def sample(device, model, mode, writer):
    log(model, mode, "warm boot")
    sim("boot", device)
    start = time.monotonic()
    for seconds in (90, 120):
        wait_until(start + seconds)
        elapsed = round(time.monotonic() - start)
        level = pressure()
        # A process can exit between listing and measuring: sample again, a few times.
        for attempt in range(5):
            try:
                report = json.loads(sim("memory", device, "--json"))
                if len(report["processes"]) != report["processCount"] or report["udid"] != device:
                    raise RuntimeError("Incomplete process tree")
                rss = rss_bytes(report["processes"])
                break
            except RuntimeError:
                if attempt == 4:
                    raise
                log(model, mode, "process tree changed while sampling; retrying")
                time.sleep(2)
        row = [model, mode, elapsed, report["totalBytes"], report["residentBytes"], rss,
               report["processCount"], level]
        writer.writerow(row)
        sys.stdout.flush()
        log(*row)


def study(model, profile, path, writer):
    check_host()
    device = str(uuid.UUID(sim("create", "leansim-study-" + uuid.uuid4().hex[:8],
                               "--model", model, "--runtime", profile["runtime"]))).upper()
    log(model, device, "first boot")
    try:
        check_host()
        sim("boot", device)
        log(model, "priming for 300 s")
        wait_until(time.monotonic() + 300)
        sim("shutdown", device)
        sample(device, model, "stock", writer)
        result = json.loads(sim("profile", "apply", device, "--profile", str(path),
                                "--tier", "aggressive", "--json"))
        expected = set(profile["tiers"]["safe"] + profile["tiers"]["aggressive"])
        if expected.difference(result["disabled"]):
            raise RuntimeError("Incomplete profile")
        sim("shutdown", device)
        log(sim("home-screen", "clear", device))
        sample(device, model, "lean", writer)
    finally:
        # Only the freshly created UDID is eligible for cleanup, even on interruption.
        subprocess.run([CLI, "shutdown", device], stdout=subprocess.DEVNULL)
        subprocess.run([CLI, "delete", device], check=True, stdout=subprocess.DEVNULL)
        log(model, device, "removed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", action="append", choices=MODELS, help="repeat to select models")
    parser.add_argument("--profile", type=Path, default=PROFILE, help="runtime profile (default %(default)s)")
    args = parser.parse_args()
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow(["model", "mode", "seconds", "footprint_bytes", "resident_dirty_bytes",
                     "rss_bytes", "processes", "host_pressure"])
    for model in args.model or MODELS:
        study(model, json.loads(args.profile.read_text()), args.profile, writer)
