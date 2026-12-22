# Phase 0 — stock baseline (2026-12-15)

Device: `leansim-baseline`, iPhone 18 Pro, iOS 27.2 (24B8117), Xcode 27.2, headless (no Simulator.app).
Machine: Mac18,5, 16 GB, already 5–7.5 GB into swap; a second (Phase 1 test) simulator was booted during runs 1–3.

## Method
`leansim memory <device>` (first prototyped as a Python script): walk the process tree under that device's `launchd_sim`, run `footprint` on every
process, sum `phys_footprint`. phys_footprint counts dirty memory including compressed and swapped pages,
which is what a simulator actually costs a RAM-starved machine. A single `footprint` call over the whole
tree (which de-duplicates shared pages) gave 8,601 MB against a per-process sum of ~8,800 MB, so there is
little sharing and the per-process sum is a fair, cheap number.

System-wide `sys_footprint` went from 15.6 GB to 29.7 GB across one boot, but that includes the other
simulator and everything else, so it is not used.

## Result (idle 90 s after boot, warm)

| Run | Boot | Processes | Footprint |
|---|---|---|---|
| first boot (cold, after create) | 24 s | 308 | 13,815 MB |
| 1 | 3 s | 213 | 9,160 MB |
| 2 | 2 s | 207 | 8,984 MB |
| 3 | 3 s | 202 | 8,828 MB |

**Baseline: ~9.0 GB footprint, ~207 processes.** Target for the lean profile (≤ 35%): **≤ 3.1 GB**.

## What the memory is
- Median process: **37 MB**; 68 processes over 50 MB hold 5.1 GB.
- By kind: daemons/agents 6.1 GB, app extensions (28 of them, mostly widgets and posters) 1.85 GB, apps 0.9 GB.
- Biggest: SpringBoard 193, Spotlight 123, PosterBoard 120, MobileCal 110, icloudmailagent ~105, sharingd 105,
  intelligenceflowd 105, maild 104, calaccessd 99, ScreenTimeAgent 97, intelligencecontextd 92,
  PridePosterExtension 91, WidgetRenderer_Default 90, PhotosPosterProvider 90, AmbientPhotoFramePosterProvider 89.
- **Per-process overhead is the cost.** In SpringBoard, 116 of 191 MB is dirty `__DATA_CONST`
  (dyld shared cache data, made dirty per process in the simulator), and almost all of it is swapped.
  The [per-process study](per-process-memory.md) found that the cost varies widely, even among processes with many frameworks.
- Cold first boot runs ~100 extra one-shot processes (News, Health, Fitness, widgets doing first-run work);
  a golden image should be booted once and settled before it is cloned.

## Where it comes from (run 3, matched by executable path)
- The runtime defines **338 launchd jobs** (329 daemons, 9 agents; 54 KeepAlive/RunAtLoad) — `research/jobs-ios-27.2.json`.
- **144 of them were running at idle: 5.5 GB.** These are what `launchctl disable` can reach.
- **62 other processes: 3.3 GB** — apps and extensions started by SpringBoard/PosterBoard, not by a plist.
  About **0.9 GB of that is wallpaper/poster extensions** (Mercury 156, Pride 91, Photos 90, Ambient 89,
  ImagePlayground 88, Weather 75, Emoji 75…) plus PosterBoard 120. Spotlight 123, MobileCal 112,
  WidgetRenderer 90, SafariLinkExtension 75.

## Leads for Phase 2
- Poster/wallpaper extensions (Pride, Photos, Ambient, PosterBoard) — set a plain wallpaper.
- Mail, Calendar, iCloud mail, Screen Time, sharingd, Apple Intelligence daemons (`intelligence*`), Spotlight.
- Widget extensions for apps nobody tests against.
- [Per-process memory study](per-process-memory.md), completed 2026-12-16. No supported setting reduced this cost.

## Result: stock vs lean, settled (2026-12-15)

`scripts/settle-study.sh` → `measurements/settle-ios-27.2.tsv`. Each device primed once (boot, 300 s,
shut down), then booted twice and measured at 90/180/300 s.

| Device | Footprint | Processes | Simulator CPU at idle |
|---|---|---|---|
| Stock | 9.0–9.4 GB | 207–212 | ~0% |
| Lean, 88 services off | 3.9–4.3 GB | 93–102 | **140–370%** |
| Lean, 87 off (sleepd kept), no Home Screen widgets | **3.8 GB** | 93 | **0%** |

**Lean is 42% of stock** and genuinely idle. Target was 35%; the rest is a later pass.

What the study found on the way:
- **Stock clones are not settled.** Every fresh `simctl clone` redoes first-boot work (PosterBoard,
  News scoring, Spotlight extraction, Maps snapshots) for minutes, at ~8 cores and +3 GB. The trim
  search's 12.3 GB "stock" was that storm, not the steady state.
- **`simctl clone` does not carry the disabled services.** A clone of the lean device booted fully stock
  (9.1 GB, 208 processes). Where launchd_sim keeps its overrides was not found in the device directory
  or the host's launchd database. Until it is, a clone needs the profile applied after it boots (73 s today,
  one `simctl spawn` per label — batch it).
- **`sleepd` cannot be disabled**: SpringBoard retries its connection ~2,700 times a second and holds a
  core while every functional check passes. Smoke now has a `quiet` check (CPU time of the device's
  processes over 10 s at idle, < 0.5 cores).
- **Home Screen widgets churn** on a lean device (the Maps and Batteries extensions restart continuously),
  so the lean Home Screen has none. Editing `IconState.plist` with the device shut down works and sticks:
  the first live confirmation of the `install_widget` approach.

## Round three, by hand (2026-12-15)

On `leansim-lean-27.2` (iPhone 18 Pro, the 87-label profile, PosterBoard off, no
widgets), measured 100–120 s after boot with every smoke check passing:

| Step | Footprint | Processes |
|---|---:|---:|
| 87 labels + PosterBoard | 2,544 MB | 73 |
| + chronod, axassetsd, AccessibilityUIServer, liveactivitiesd, mediaremoted, MediaRemoteUI, voiced, speechmaintenanced | 1,889 MB | 62 |
| + AuthenticationServicesAgent, linkd, contactsd, mobileassetd, profiled | 1,705 MB | 57 |

That is 19% of stock's 9.0 GB. A test app (SwiftUI, NaturalLanguage and WebKit) builds,
installs, loads sample data, scores sentiment and renders a WebKit view on it (3.3 GB with the app,
Settings and Safari all running). AXe's describe-ui and tap work without
AccessibilityUIServer.

**Resident vs footprint.** `leansim memory` now reports both. Resident (dirty
minus compressed/swapped) is not stable: the same idle lean device read
1,284 MB and 118 MB a minute apart, as the host compressor took its pages. The
stock trial device read 3.3 GB resident against 10.7 GB footprint. Footprint is less sensitive to
host memory pressure, so it stays the number leansim optimises.

**What is left belongs to SpringBoard.** Spotlight.app (135 MB) relaunches the
moment SpringBoard returns Home; MercuryPosterExtension (wallpaper, 118 MB) and
InputUI (keyboard, 105 MB) relaunch at once when killed. None has a launchd job
of its own.

**Traps found.** A capture at an accessibility text size left the device there,
and the next smoke run's Keyboard row was off screen (capture now restores
appearance, text size and status bar). The simulator runtime has no `/bin/sh`
and its `launchctl` reads no commands from stdin, so profile changes run as
parallel `simctl spawn launchctl` calls: about 2 s for 95 labels.

## Round three, finished (2026-12-16)

- The round-two search accepted PosterBoard and routined. It rejected the watch
  companions and bulletindistributord as "not found", but they are not missing:
  launchd loads them into `user/501` from `NanoLaunchDaemons` about 15 s after
  boot, and they **ignore `launchctl disable`** in either domain. Booting them out
  after boot holds them for the rest of the session. The profile lists them as
  `lateJobs`, apply records them on the device, and `Simulator.boot()` boots them
  out (`bootOutLateJobs`, polling up to 60 s).
- Category study (`scripts/category-study.sh`, `measurements/categories-ios-27.2.tsv`):
  each category switched back on alone passes smoke and stays quiet, except
  widgets, where ScreenTimeAgent retried `com.apple.dmd` ~3,400 times a second.
  dmd now belongs to widgets: with it, widgets on reads 2,190 MB at 0.00 cores.
- **Final lean idle: 1,328 MB footprint, 50 processes, 0.01 cores**, every smoke
  check passing, `leansim boot` in 15 s. That is 15% of stock's 9.0 GB.
  The test app builds, installs and runs on it.
- Device model barely matters: an iPhone SE read 1,687 MB against the 18 Pro's
  1,705 MB on the same profile.

## Templates and the pool (2026-12-16)

iPhone 18 Pro, iOS 27.2, aggressive tier, no categories enabled, with one simulator booted at a time.

- **Where the overrides live.** They are not in the device's files. `launchd_sim` has a `%s/disabled.plist`
  format string, but no such file exists under the device, `~/Library` or the host's launchd database.
  The labels appear only in leansim's own record and in logs. They survive a reboot of the same UDID
  and a swap of its whole data directory, so CoreSimulator holds them by UDID. A clone gets a new UDID
  and boots stock (227 processes, 9.7 GB). *Found later: [new slots without a stock boot](#new-slots-without-a-stock-boot-2026-12-22).*
- **Stripping after a stock boot is not enough.** Disabling and booting out the 109 labels on the
  booted clone left 85 processes and 2.7 GB. On-demand daemons that the stock boot had started
  (healthappd, MobileCal, nanotimekitcompaniond…) stayed resident. One reboot gave 49 processes and 1,300 MB.
- **Copied data migrates once.** The data holds absolute paths containing the UDID (LaunchServices
  store, preferences, Spotlight). Its first boot on another UDID runs datamigrator, and installd,
  appstored, itunesstored and others stay resident: 61 processes and 1,706 MB. The second boot is clean.
  Booting the template once more did not help. Release therefore boots the slot once after the reset.
- `clonefile(2)` copies the 4.2 GB data directory in under a second, protected locationd caches included.
  `cp -c -R` fails on those caches.

| Step | Time | Result |
|---|---:|---|
| `template create` (boot, apply, prime 300 s) | 6 min 16 s | 0.01 cores at the end |
| `pool acquire`, new slot (clone, stock boot, strip, reboot) | 39 s | 1,255 MB, 49 processes, all smoke checks pass |
| `pool release` (reset + one settling boot) | 21–23 s | |
| `pool acquire`, idle slot | 15–34 s | 1,293–1,390 MB, 49–51 processes, all smoke checks pass |

**Exit test.** Three slots (1,255–1,259 MB and 49 processes each), Xcode open, and a clean test-app
`run-app` onto all three (9 s build, then about 2.2 GB and 77 processes per device with the app
running). `kern.memorystatus_vm_pressure_level` stayed at 1 (normal) across 97 samples taken 2 s
apart, free memory stayed at 53% or more, and swap went from 3.20 to 3.06 GB.

## Checkpoints (2026-12-16)

On a settled iPhone 18 Pro pool slot running iOS 27.2, save and restore cloned the data directory
on APFS and kept the same UDID. Wall times include the client call.

| Operation | Time |
|---|---:|
| Save while shut down, no boot | 0.33 s |
| Restore while shut down, no boot | 1.27 s |
| Save from booted through reboot | 19.61 s CLI, 18.86 s MCP |
| Restore from booted through reboot | 17.60 and 20.0 s CLI, 20.36 s MCP |

After saving the test app's state, we changed a default from `before` to `after`, added a file in Documents
and switched to dark appearance. Restore brought back `before`, an empty Documents directory
and light appearance. The app launched again. MCP list, save, restore and delete also worked.

The first restored boot measured 1,257 MiB and 49 processes, then 1,317 MiB and 49 processes
after 30 s. The MCP run measured 1,375 MiB and 51 processes. `com.apple.datamigrator` was present
on the MCP run and after an ordinary save reboot. We saw no elevated 61-process footprint like
the first cross-UDID boot, so restore skips the pool's extra settling boot.

## Device models, stock vs lean (iOS 27.3, 2026-12-16)

`scripts/model-study.py` makes a fresh device per model. It boots it stock, primes it for 300 s,
then warm-boots it and samples at 90 and 120 s. Next it applies `profiles/ios-27.3.json`
(aggressive tier), clears the Home Screen widgets, warm-boots lean and samples again. Then it
deletes the device. One study device ran at a time, beside one unrelated stock iPhone Air
(8.7 GB). Raw rows are in `measurements/models-ios-27.3.tsv`. The table shows the 120 s samples.

| Model | Stock footprint | Processes | Lean footprint | Processes | Lean / stock |
|---|---:|---:|---:|---:|---:|
| iPhone 18 Pro | 8,412 MB | 196 | 1,441 MB | 54 | 17.1% |
| iPhone 18 Pro Max | 8,347 MB | 197 | 1,439 MB | 54 | 17.2% |
| iPhone 17e | 8,111 MB | 193 | 1,379 MB | 54 | 17.0% |
| iPhone SE (3rd generation) | 8,341 MB | 194 | 1,375 MB | 54 | 16.5% |
| iPhone Air | 8,411 MB | 196 | 1,380 MB | 54 | 16.4% |

- **The model barely matters.** Stock is 8.1–8.4 GB and lean is 1.38–1.44 GB on every model,
  16–17% of stock. The process counts are the same.
- iOS 27.3 lean runs 54 processes against 27.2's 49–50 and sits about 100 MB higher, consistent
  with the 27.3 slot reading (1,421 MB, 55 processes).
- **Resident readings do not compare across samples.** The resident-dirty column swung from 0.3 to
  3.4 GB for stock devices of the same model a minute apart. It follows how much of the device the
  host compressor had taken, which depends on the other simulator and on pressure (1–2 during
  stock boots). The ps RSS sum counts shared pages once per process, so it exceeds footprint.
  Footprint is the number to compare.
- The first 17e run aborted when a process exited between listing and measuring. The script now
  samples again (up to five tries). The 17e row comes from the complete rerun.

## New slots without a stock boot (2026-12-22)

iPhone 18 Pro, iOS 27.3, Xcode 27.3, aggressive tier, on the same 16 GB Mac.

- **Where the overrides live.** `/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist`,
  a dictionary of label → true (disabled) or false. launchd_sim reads it at every boot, whoever boots the
  device. [attrapp](https://github.com/everlof/attrapp) by David Everlöf writes this file, and reading its
  source is how we found the location. The earlier search missed it by looking only under the device,
  `~/Library` and the host's launchd database.
- **Writing it before a copy's first boot makes that boot lean**, with all 127 services off.
- **One lean boot is not enough.** The copied data still migrates about 15–20 s after its first boot, and
  fitcored, activitysharingd, intelligenceplatformd and six others stay resident: 1,706 MiB and 61 processes.
  After a reboot the same slot measured 1,352 MiB and 52. A new slot therefore gets the same reset as a used
  one, which boots it long enough to migrate and saves its baseline, and is then booted for its owner.

| New slot | Seconds to acquire | Highest footprint seen | Footprint after 25 s | Processes |
|---|---:|---:|---:|---:|
| No services enabled | 62 | 1.8 GiB | 1,414 MiB | 53 |
| Six services enabled | 63 | 2.8 GiB | 1,915 MiB | 62 |

One run each, while two other simulators were in use. The highest footprint comes from samples a few seconds
apart, so a short peak could be missed. Both slots passed every smoke check. For the first one, releasing
took 6 s and acquiring it again 27 s.

**It saves memory, not time.** The stock first boot took about 9 GB for a moment and needed 50% of the Mac's
memory to be available. New slots now need 20%, like used ones. Acquiring one used to take 46–52 s. It takes
longer now because the reset includes the 25 s check for late jobs, but the first release no longer needs a
full reset.
