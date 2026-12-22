# leansim

An experiment in running iOS simulators with less memory, so that several can run at once for AI coding agents. leansim is a headless CLI and MCP server. It boots CoreSimulator devices with system services the app under test doesn't need switched off, then measures what that saves.

> [!NOTE]
> **Origin.** David Smith ([@_davidsmith](https://x.com/_davidsmith)) described **nanosim**, his own lean simulator manager for agents, on [Developing Perspective #235](https://www.developingperspective.com/). nanosim isn't public. leansim is an independent attempt to reproduce the idea from that description, and is entirely inspired by it. It isn't affiliated with David or nanosim and contains none of his code.
>
> **If David publishes nanosim, I'll most likely sunset this project** and point to his. The measurements and research will remain available.

This README reports what we measured, how we measured it, what didn't work and what's still open. The goal is a shared, reproducible starting point that others can check, correct and extend. Measurements from other machines and runtimes are the most useful contribution right now (see [Help wanted](#help-wanted)).

## Results

### Memory per idle device, stock vs lean (iOS 27.3)

| Model | Stock footprint | Stock processes | Lean footprint | Lean processes | Lean / stock |
|---|---:|---:|---:|---:|---:|
| iPhone 18 Pro | 8,412 MiB | 196 | 1,441 MiB | 54 | 17.1% |
| iPhone 18 Pro Max | 8,347 MiB | 197 | 1,439 MiB | 54 | 17.2% |
| iPhone 17e | 8,111 MiB | 193 | 1,379 MiB | 54 | 17.0% |
| iPhone SE (3rd generation) | 8,341 MiB | 194 | 1,375 MiB | 54 | 16.5% |
| iPhone Air | 8,411 MiB | 196 | 1,380 MiB | 54 | 16.4% |

Source: [`measurements/models-ios-27.3.tsv`](measurements/models-ios-27.3.tsv), produced by [`scripts/model-study.py`](scripts/model-study.py). Each row is **one** device and **one** sample (n = 1), taken 120 s after a warm boot. The 90 s samples are in the same file. The profile switched off 109 services at the time. It now switches off 127. Each device was measured stock first, then lean. The lean measurement combines two changes: the profile's services switched off and the Home Screen widgets removed. To reproduce: `swift build` (the script uses the debug build), then `python3 scripts/model-study.py > my-run.tsv`.

On iOS 27.2 (iPhone 18 Pro), three warm stock boots measured 9,160, 8,984 and 8,828 MiB with 202–213 processes. The final lean profile measured 1,328 MiB and 50 processes, or 15% of the 9.0 GB mean. See [`docs/baseline.md`](docs/baseline.md).

### Pool follow-up

A [controlled pool comparison](docs/pool-investigation.md) on Xcode 27.3 measured 1,382 MiB for a fresh direct device, 1,386 MiB for a slot from that device and 2,637 MiB for a slot from an older template. All used the same model and profile. Check your own template before budgeting for concurrent agents. The current pool supports non-destructive template refresh, same-device APFS baselines and optional early MCP access. See [pool usage](docs/usage.md).

### Other measurements

| What | Result | Conditions | Source |
|---|---|---|---|
| Idle CPU, lean | 0.01 cores | iOS 27.2, CPU time of the device's processes over 10 s | [baseline](docs/baseline.md#round-three-finished-2026-12-16) |
| Three lean devices + Xcode + a build | Memory pressure level 1 (normal) in all 97 samples taken 2 s apart, free memory ≥ 53%, swap 3.20 → 3.06 GB | iOS 27.2, one app built and launched on all three | [baseline](docs/baseline.md#templates-and-the-pool-2026-12-16) |
| Getting a lean device from the pool | 15–34 s (idle slot), 62–63 s (new slot) | Few runs, one machine. Idle on iOS 27.2, new on iOS 27.3 | [idle](docs/baseline.md#templates-and-the-pool-2026-12-16), [new](docs/baseline.md#new-slots-without-a-stock-boot-2026-12-22) |
| Checkpoint restore | 17.6–20.4 s booted, 1.27 s shut down | iOS 27.2, 3 booted restores | [baseline](docs/baseline.md#checkpoints-2026-12-16) |
| Size of one screen as text | `screen`: 0.6–2 KB; raw AXe tree: 240–310 KB | Size in bytes, not tokens. A handful of Settings and app screens. | [MCP design](docs/mcp-surface.md) |

Not measured: the same three-device test with stock devices, comparisons against `simctl erase`, token counts, and Intel Macs.

### How the numbers were calculated

- **Footprint** is the sum of `phys_footprint` from `footprint(1)` over every process under the device's `launchd_sim`. It includes compressed and swapped pages, which is what a device costs a memory-constrained Mac. In one cross-check on a stock device, a single `footprint` call over the whole tree, which counts shared pages once, read 8,601 MiB against a per-process sum of ~8,800 MiB. So on that run little memory was shared and the sum was a fair approximation. Neither figure says exactly how much memory the host gets back when a device shuts down.
- **Lean / stock** is lean footprint divided by stock footprint for the same model and sample time.
- **Resident memory isn't used for comparisons.** On the same idle device it read 1,284 MiB and 118 MiB a minute apart, as the host compressor took pages. Stock devices of the same model swung from 0.3 to 3.4 GB. Footprint was stable.
- **Stock devices were primed first.** Each was booted once and left 300 s to finish first-boot work, then shut down. A device that hasn't been primed runs first-boot work for minutes, at ~8 cores and +3 GB, which would inflate the stock number.
- **Units.** Values come from bytes and are divided by 2²⁰ (MiB). Some older docs label them "MB".

### Limitations

- **One machine:** a 16 GB Apple silicon Mac mini (Mac18,5) running macOS 27.2.1, with Xcode 27.2 for the tables above and Xcode 27.3 for the pool and app studies. It was already 3–7.5 GB into swap, and another simulator was booted during some runs. The `host_pressure` column of the model study records the pressure level at each sample.
- **Small samples.** Most rows are a single run. There are no confidence intervals.
- **Idle only.** Memory with an app running is higher. Example: ~2.2 GB and 77 processes per lean device with one app running.
- **Lean devices are missing features.** Anything in a stripped category may not work until it's re-enabled. The smoke test covers the Home Screen, SpringBoard stability, a widget, Settings, keyboard input, Safari and idle CPU. It doesn't cover everything an app might use.
- **No comparison with nanosim.** It inspired this experiment, but its implementation and measurement method aren't public, so we make no performance comparison.

## What leansim is

leansim **is not a simulator.** CoreSimulator does all the emulation. leansim:

1. never opens Simulator.app, and drives devices through `simctl` and [AXe](https://github.com/cameroncooke/AXe);
2. disables a set of launchd services on each device (127 on iOS 27.3's aggressive tier), grouped into categories that can be re-enabled per device, whole or one service at a time;
3. exposes devices to agents over a CLI and an MCP server.

## What we tried

In chronological order, on iOS 27.2 and an iPhone 18 Pro.

| Step | Footprint | Processes | Finding |
|---|---:|---:|---|
| Stock, primed | ~9,000 MiB | ~207 | 144 launchd jobs held 5.5 GB. About 60 apps and extensions started by SpringBoard held 3.3 GB, ~0.9 GB of it wallpaper extensions. |
| 88 services off | 3.9–4.3 GB | 93–102 | **The device used 1.4–3.7 cores at idle** while every functional check passed. SpringBoard was retrying `sleepd` ~2,700 times a second. We added the idle-CPU check because of this. |
| 87 off (`sleepd` kept), no Home Screen widgets | 3.8 GB | 93 | Stock widgets crash-loop on a lean device, so lean devices start with an empty Home Screen. |
| + PosterBoard off | 2,544 MiB | 73 | The current wallpaper still draws. |
| + 13 more by hand | 1,705 MiB | 57 | |
| Automated trim search, late jobs booted out | **1,328 MiB** | **50** | Some watch daemons load ~15 s after boot and ignore `launchctl disable`, so leansim boots them out after each boot. |

Dead ends:

- **Cloning a lean device.** `simctl clone` produces a stock device (227 processes, 9.7 GB). CoreSimulator keeps disabled services by UDID, outside the device's files, and we couldn't find where, so pool slots keep their UDID and only their data directory is reset (an APFS `clonefile`). **Solved on 22 December 2026, thanks to [attrapp](https://github.com/everlof/attrapp):** launchd reads them at every boot from `/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist`. leansim now writes that file before a copy's first boot. See [the measurements](docs/baseline.md#new-slots-without-a-stock-boot-2026-12-22).
- **Sharing memory between processes.** About 65% of a lean device's footprint (851 of 1,315 MiB) is dirty `__DATA_CONST`. Simulator dyld maps its shared cache privately in each process. No supported setting changed this. See [the study](docs/per-process-memory.md).
- **Re-enabling the `widgets` category alone.** It failed the idle check (ScreenTimeAgent retried `com.apple.dmd` ~3,400 times a second). Moving `dmd` into the category fixed it: 2,190 MiB at 0.00 cores.
- **Settings search.** It launches ~40 App Intents extensions (~2 GB) that stay resident.

## What's built

- **Lean profiles** for iOS 27.2 and 27.3, plus a smoke test that includes the idle-CPU check.
- **Service categories:** `widgets`, `notifications`, `location`, `storekit`, `sharing`, `accounts`, `files`, `wallpaper`, `siri-intents`, `watch`, `media`, `accessibility`, `health-fitness` and `other`. All are stripped by default and can be re-enabled per device with `--enable`, which also takes a single service such as `com.apple.healthd`. A whole category can cost gigabytes that one app doesn't need: see [the app study](docs/app-benchmark.md).
- **A trim search harness.** It clones, strips, reboots, smoke-tests, and bisects on failure, so profiles for new runtimes can be generated.
- **Templates, a pool and checkpoints.** Boot admission checks memory pressure and disk headroom, and pool admission also checks available memory.
- **`run-app` and `capture`.** Build once, install on several devices, and take screenshots across locales, appearances and text sizes.
- **An MCP server (36 tools).**
  - Reads: a compact `screen` with element refs, including views from other processes such as the Health and share sheets, alerts, logs (including the app's stdout and stderr) and crash reports.
  - Actions return the settled screen afterwards.
  - Setup tools work without the UI: settings, permissions, app container data and app reset.

Usage for all of the above is in **[docs/usage.md](docs/usage.md)**.

## Safety

leansim runs Apple's developer tools with your user's permissions, and its MCP server lets an AI agent drive them. It is built to keep that contained:

- **The MCP server only acts on simulators leansim created:** devices made through `create_lean_device`, `clone` or the CLI, and pool templates and slots. Your own simulators can't be erased, deleted or changed by an agent. To let it use one, run `leansim adopt <device>`. To lift the limit entirely, start the server with `leansim mcp --allow-any-device`.
- **Pool devices are leased.** `acquire` returns a lease. Releasing the device, or running a destructive tool on it (erase, delete, restore, profile, checkpoint, uninstall, reset_app), requires that lease, so one agent can't discard another's device.
- **Each slot has its own data.** Slots are copies of a template, and leansim corrects the paths inside a copy before it boots, so sessions don't share app data through the template.
- **App data stays in the app's container.** File paths, SQL queries (read-only SELECTs through the SQLite library, no ATTACH and no file functions) and resets are checked to stay inside the selected simulator.
- **Screenshots are saved only as `.png`** and never overwrite a file that isn't already a PNG.

Two tools are as trusted as the agent itself: `run_app` builds an Xcode project, which runs that project's build scripts on your Mac, and `install_app` installs any `.app` you point it at. Only connect leansim to agents you'd let run `xcodebuild` in your projects.

The service profiles are experimental and unsupported by Apple. They switch off parts of iOS and may break with any Xcode or runtime update. Report vulnerabilities as described in [SECURITY.md](SECURITY.md).

## Help wanted

Open problems, roughly in order of usefulness:

- [ ] **Measurements from other Macs.** Different RAM, chips, macOS and Xcode versions. See [CONTRIBUTING.md](CONTRIBUTING.md) for what to run and what to include.
- [ ] **More runs per configuration** so the results have variance and confidence intervals.
- [ ] **Profiles for other runtimes** (older iOS, iPadOS, newer releases), made with the trim search.
- [ ] **Sharing dirty `__DATA_CONST` across simulator processes**, which is the largest remaining cost.
- [ ] **Apps that break on a lean device.** Report which category they needed.
- [ ] A `services` tool to re-enable a category on a running device.
- [ ] `install_widget` / `home_screen`. Editing `IconState.plist` offline already works.
- [ ] Orientation, hardware keyboard and preset notification permissions in `set`.
- [ ] Several runtimes in one pool, and a way for a human to watch devices without Simulator.app.
- [ ] Research: "Open in…" file handoff, StoreKit control, Lock Screen widgets, Live Activities.

## Quick start

You need macOS 14 or later, Swift 6, Xcode with an iOS Simulator runtime (tested with Xcode 27.2 and 27.3, and iOS 27.2 and 27.3), and Homebrew.

```sh
brew tap cameroncooke/axe && brew install axe
swift build -c release -j 2

R=com.apple.CoreSimulator.SimRuntime.iOS-27-3
.build/release/leansim template create --model "iPhone 18 Pro" --runtime $R --profile profiles/ios-27.3.json   # ~6 min
.build/release/leansim pool acquire --model "iPhone 18 Pro" --runtime $R --owner me

claude mcp add leansim -- "$PWD/.build/release/leansim" mcp
```

## Repository map

| Path | Contents |
|---|---|
| `Sources/LeanSimCore` | Devices, profiles, pool, checkpoints, screen, input |
| `Sources/leansim`, `Sources/LeanSimMCP` | CLI and MCP server |
| `profiles/` | One lean profile per iOS runtime |
| `measurements/` | Raw measurement data (TSV, JSON) |
| `scripts/` | The scripts that produced it |
| `research/` | Launchd job inventories and trim candidates |
| `docs/` | [Usage](docs/usage.md), [baseline](docs/baseline.md), [per-process memory](docs/per-process-memory.md), [pool study](docs/pool-investigation.md), [app study](docs/app-benchmark.md), [performance review](docs/performance-review.md), [MCP design](docs/mcp-surface.md) |

## License

[MIT](LICENSE). leansim drives Apple's Xcode tools and [AXe](https://github.com/cameroncooke/AXe), which have their own licenses and aren't included here.

## Acknowledgements

David Smith, for the idea and for describing it in public. Cameron Cooke, for [AXe](https://github.com/cameroncooke/AXe). David Everlöf, for [attrapp](https://github.com/everlof/attrapp), whose published source showed where launchd keeps a simulator's disabled services. leansim contains none of its code.
