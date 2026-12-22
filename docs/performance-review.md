# leansim on a 16 GB Mac mini

Performance review · 21 December 2026 · revision `8057f3a`

**Optimize for completed, correct agent tasks per minute while the Mac stays responsive.** Keep the current aggressive profile as the baseline. The next gains I would pursue are fewer boots between agents, less time waiting for a usable screen, and control over how many expensive operations run at once.

**My first three decisions**

1. Make pool status read-only. I reproduced a race in which listing the pool dropped a newly registered lease.
2. Budget for the actual pool workload. A fresh pool slot reached **2,637 MiB idle**, about **1.2 GiB above** the published same-model sample. The app and screenshot workload on another slot reached **3,313 MiB**.
3. Pilot a clean APFS snapshot per slot. One reset and reboot took **33.0 s** against **65.3 s** for the current synchronous handoff. Separately, test early access while late jobs are being removed. Do not add the projected savings until both run together.

## What the evidence supports

I recalculated the [iOS 27.3 study](../measurements/models-ios-27.3.tsv) from bytes. Across five models at the recorded 120-second mark, mean stock footprint was **8,324 MiB** and lean was **1,403 MiB**, an 83.2% reduction in the ratio of means. Lean models spanned only 66 MiB. The 18 Pro alone moved 62 MiB between its 90- and 120-second samples. Pick the model for layout coverage. There is little evidence for choosing a smaller screen to save memory.

These are five different models with one stock-first pair each. The [study clock](../scripts/model-study.py#L67) starts when `leansim boot` returns, so lean can get extra settling time during late-job polling. The treatment also removes widgets. This is strong evidence for the combined recipe on this machine, weak evidence for small differences, and insufficient to predict concurrency. Summed process footprint includes compressed and swapped pages and misses host work outside the process tree. Dividing 16 GiB by 1.4 GiB would give a misleading capacity estimate.

Two prior results should shape engineering priorities.

* The [three-device build trial](baseline.md#templates-and-the-pool-2026-12-16) grew from about 1.26 to 2.2 GB per slot with the app open. It tested one build shared across three devices. Three independent agents compiling, indexing and capturing at once remain untested.
* In the [agent transcript sample](mcp-surface.md#evidence-how-agents-have-actually-used-the-simulator-here), there were 249 Xcode build/test calls, 109 screenshots and zero AXe interactions. Those counts describe workflows before good UI tools were available. Weight the build-to-screenshot path heavily and keep a separate interactive benchmark.

## What I measured here

Apple M6, 12 CPU cores, 16 GiB, macOS 27.2.1 (26B131), Xcode 27.3 (27C47), iOS 27.3. I used the existing release executable. The original studies used an earlier Xcode. All new timings are exploratory. The [CLI measurements](../measurements/performance-review-ios-27.3.tsv) give wall time per operation, excluding probes, and snapshots taken immediately after selected operations. NA indicates no measurement.

**The memory gate can say yes under pressure.** With three unrelated simulators running and all three registered slots idle and marked ready, 31 samples at one-second intervals showed `kern.memorystatus_level` at 35–36 and `kern.memorystatus_vm_pressure_level` at 2 throughout. The current ready-slot threshold is 20. Over the same 30 seconds, `vm_stat` recorded 52 swap-ins and zero swap-outs. That is a disagreement between signals, with no evidence of sustained swap writes in this interval. After shutting down those simulators the readings were 61 and 1. Other host activity was uncontrolled. I did not attempt a fourth boot.

**Slot A, scripted agent workload.** I used an isolated registry containing only a reference to the existing shut-down iPhone 18 Pro template (aggressive, no categories re-enabled). The CLI created a fresh disposable slot. I used Python's monotonic clock around each CLI invocation, sampled the process tree with `ps`, and checked that every reported process had a footprint row. Measurements are sequential snapshots, with no 120-second wait.

| Point in the session | Footprint | Processes |
|---|---:|---:|
| New slot after a 52.92 s acquire | 2,659 MiB | 97 |
| After synchronous release and a 29.07 s ready acquire | 2,291 MiB | 85 |
| After installing a one-label SwiftUI app, launching, waiting for text and reading five screens | 2,844 MiB | 102 |
| After four light/dark capture pairs | 3,313 MiB | 112 |
| Same slot restored from its own clean checkpoint, then booted | 2,305 MiB | 86 |
| After reinstall, launch, normal release and another ready acquire | 2,301 MiB | 86 |

All four pre-app checks reported 109 managed services. That count alone does not establish that late jobs are gone or that memory has settled. The app container lookup returned a nonzero exit status after both reset paths. I did not distinguish a missing app from other lookup failures. Further isolation tests are necessary.

**Slot B, idle control.** A separate new slot from the same template took 48.48 s to acquire, 36.21 s to release and 28.63 s to reacquire. I left it untouched by apps and UI automation until the last sample. At 0, 30, 90 and 120 seconds after acquire returned, footprint was **2,308 → 2,551 → 2,603 → 2,637 MiB** and process count was **86 → 92 → 93 → 94**. All 109 overrides were still reported as managed. A separate 10-second sample of the same 91 descendants at both ends measured about 0.009 CPU cores. A device can be quiet and still occupy much more memory than expected.

The published 18 Pro pair ended at 1,441 MiB and 54 processes. I would investigate that **1,196 MiB gap** before chasing the last few dozen MiB in the original profile. Here, `healthappd` (116 MiB) and `knowledgeconstructiond` (65 MiB) were present from the first sample. `merchantd` (65 MiB), `nebulad` (56 MiB) and `imageplaygroundd` (53 MiB) appeared later. These are leads. The old TSV lacks a process breakdown, so we cannot identify which processes account for the historical difference.

### How to explain the footprint gap

On the same runtime build (24C64) and Xcode, compare a fresh, directly profiled device, a slot from a newly primed template and a slot from the existing December 16 template. Repeat after a same-UDID reboot with no data swap. Match language, widgets, enabled categories and timing from both boot start and command return. Diff per-process bytes and loaded jobs at 30, 120 and 300 s. If only the old template is heavy, rebuild and add template invalidation. If both pool cases are heavy, inspect migration and priming. If all are heavy, isolate toolchain and host differences. This run cannot establish a regression or its cause.

### Time spent waiting

Synchronous releases took 36.38 and 37.04 s. Ready acquires took 29.07 and 28.58 s. On the second acquire, a separate `axe describe-ui` probe started about three seconds into the request and returned Home Screen icons by **4.8 s**. Child process sampling at roughly 200 ms intervals showed `bootstatus` followed by repeated late-job checks. The roughly 24-second gap is an opportunity to overlap work. Home Screen visibility does not prove that install, launch, text input or every profile feature is ready.

**A cheaper reset worked once.** After the first synchronous release I saved a clean, shut-down checkpoint of the slot (0.30 s). After the captures I shut it down (3.22 s), restored that checkpoint without booting (1.05 s), then booted normally (28.72 s). Total **32.98 s** from millisecond timings. Ordinary release plus acquire took **65.45, 65.63 and 64.85 s** across both slots (mean 65.31 s). I used existing commands to prototype the shortcut. Preceding workloads differed. It omits lease turnover and user-checkpoint cleanup. MCP release already returns early, so the potential saving is in background resource use and time until the same slot can serve another agent.

**Capture.** I ran the same CLI pair four times, always waiting for the text `leansim smoke`. The default, zero, zero, default sequence took 8.38, 6.74, 5.72 and 9.82 seconds. Mean wall time was 9.10 versus 6.23 seconds per pair. Both variants produced PNGs every time. This tiny static view says nothing about animations, image loading or screenshot equivalence. It does show that the built-in delay is worth targeting. The memory growth above is associated with the entire session. Without an idle control of equal duration and repeated cycles it does not establish a leak.

**UI overhead.** In 20 warm, interleaved requests per method through one release MCP process, median `list_devices` took 81 ms, `screen` 422 ms and `tap(ref)` 451 ms. I used a temporary registry, real inventory, and a stand-in for AXe that replayed a recorded 309,451-byte Settings General tree and accepted taps without doing anything. The compact reply was 713 bytes. This isolates the fixed wait, command launches, parsing, caching and transport from live automation. The five live CLI `screen` calls on the simple app took 573–613 ms, median 596 ms. The two workloads and transports differ, so subtracting their medians would not isolate AXe.

**Live Settings navigation.** The first attempt on slot A used the English label “General” and failed on the Portuguese UI. After slot B's idle samples, I matched `com.apple.settings.general`, tapped its current ref and used the returned back-button ref. Five round trips succeeded. Median CLI times were 787 ms to read Settings, 2.157 s to open General and 1.122 s to return. Footprint afterward was 2,976 MiB across 101 processes. Prefer identifiers for scripted flows, return refs for discovery, and measure the two navigation directions separately. Medians on this small sample describe these screens only.

## Changes I would ship, in order

### 1. Make the pool predictable under load

**Fix a race first.** [Pool status](../Sources/LeanSimCore/Pool.swift#L466) inventories devices before taking the registry lock and then prunes the current registry with that older list. During a slow acquire, an agent asking for status can observe the inventory before a clone exists, wait for the lock, then remove the newly committed slot and lease from the registry. I reproduced the interleaving with an isolated registry. I held its lock, started the release CLI’s `pool list --json`, verified the reader had opened the lock file, created a disposable shut-down simulator, wrote a synthetic leased slot for it, and unlocked. The reader returned `[]` and the stored slot count went from one to zero while CoreSimulator still listed the device. I deleted that test device. This simulates the writer side of acquire without requiring a real boot. Make status read-only using the existing atomic `read()`, show missing or transitional entries, and reconcile separately with a fresh inventory and matching generation. Test the exact interleaving with a blocked fake clone. A frequent status poll should never orphan a running device.

**Separate ownership from capacity.** [Acquire](../Sources/LeanSimCore/Pool.swift#L288) and synchronous [release](../Sources/LeanSimCore/Pool.swift#L368) hold an exclusive file lock through slow operations. An agent that wants to free RAM can wait behind another's boot. Meanwhile [background settling](../Sources/LeanSimCore/Pool.swift#L408) claims a whole batch, boots outside the lock and skips the memory gate. Each MCP release can start a new worker. A matching slot being settled looks occupied, so the next request can trigger a fresh stock boot.

* Persist a reservation with a unique generation under a short lock. Perform slow work outside it under a per-device lock. Recheck the generation before publishing the result. Recover abandoned reservations against actual device state. A delayed worker must never clear a newer lease. Count only verified, shut-down, ready slots toward [prewarm](../Sources/LeanSimCore/Pool.swift#L343).
* Start with **one expensive boot at a time across processes** on this Mac. Use a separate host-wide permit shared by CLI, MCP, prewarm, restore, background cleanup, and implicit boots in [run-app](../Sources/LeanSimCore/Build.swift#L74) and [capture](../Sources/LeanSimCore/Capture.swift#L65). A Swift actor in one server cannot coordinate other agents. Allow shutdown immediately. Prefer a nearly ready matching slot to an expensive new one. Return a bounded wait or a retry reason, with demand ahead of maintenance.
* Combine recent pressure, swap-out rate, disk headroom and outstanding reservations. The [current gate](../Sources/LeanSimCore/Pool.swift#L86) falls back to 100 on a failed read. Report unknown, pause speculative work, and require a healthy interval before resuming. Keep the 20/50 thresholds as provisional secondary checks. Calibrate against latency and pressure under load. Do not use accumulated swap usage alone as a veto.
* For practical use now, prewarm shut-down slots when quiet, start with two active leases, share one build, and add a third only if measured throughput improves. Treat that as a starting experiment. Never evict someone else's simulator to meet the budget.

### 2. Give each slot its own clean starting point

The [current reset](../Sources/LeanSimCore/Pool.swift#L211) copies the template's data to a different UDID. That requires a migration boot on every release. The [checkpoint implementation](../Sources/LeanSimCore/Checkpoint.swift#L134) already supplies the APFS clone and atomic swap needed to remove that repeated work.

1. During provisioning, do the existing migration and settling boot once. While shut down, save a private baseline for that slot before the first user ever touches it. Keep it separate from named checkpoints, which release deletes. Never promote a previously leased state.
2. On release, invalidate the lease, shut down, discard session-specific state, and atomically clone the slot's baseline back into its own data directory. Clear host-side screen refs and launch records for the old generation. Mark ready only after success. Keep the slot shut down.
3. Bind the baseline to UDID, template revision, runtime build, toolchain, tier, enabled categories and profile digest. Launchd overrides live outside the cloned data. If an agent changed them, reconcile against the intended profile or quarantine and reprovision. The [current repair](../Sources/LeanSimCore/Profiles.swift#L225) skips partially missing overrides when any owned label remains disabled.
4. Fall back to the existing template path on invalidation. Track actual free space as clones diverge on the internal APFS volume. A logical directory size cannot tell us how much unique storage the baseline adds.

**Acceptance test** — alternate both paths on disposable slots for 20 cycles each. Mutate app files, defaults, permissions, appearance, keychain, profile categories and cached refs. Check the next lease for residue, including after an interrupted swap. Reject any leak. Target a median under 6 s from release to clean shutdown-ready state and no regression in subsequent boot footprint or quiet CPU. Measure the combined handoff as well, so shifting work to acquire cannot pass.

### 3. Separate first useful work from late-job cleanup

[Boot](../Sources/LeanSimCore/Devices.swift#L75) waits for override repair, any required reboot, then [polls seven late jobs](../Sources/LeanSimCore/Profiles.swift#L282) individually. The no-hit path waits about 25 s, a partial match can reach 60 s, and individual commands can overrun those budgets. A failed bootout is currently counted as done. The caller also suppresses errors.

Keep override repair and any second boot on the critical path. Then probe the requested capability. For UI work, try a real tree read. For deployments, verify install and launch separately. Let an agent opt into early access while a worker finishes and verifies late-job removal. Keep the memory reservation until cleanup finishes. Report cleanup as pending, verified or degraded. Cancel stale work on shutdown, restore, release or a new boot generation. Keep strict readiness for smoke tests and benchmarking.

Start by logging each phase and the actual late labels seen. Test one domain listing per poll against the individual probes before replacing them. Bound every child by the remaining deadline. The experiment succeeds if first correct app screens arrive sooner with no increase in failed launches, background CPU, peak pressure or surviving late jobs. Never count a faster return alone.

### 4. Make build-to-screenshot the fast path

* **Build once across requests.** [Build.swift](../Sources/LeanSimCore/Build.swift#L15) already shares a build within one call. Independent agents targeting the same project and scheme can also share a DerivedData path and try to write it concurrently. Serialize writers per path across processes. Only combine in-flight builds with matching immutable inputs, including source revision and uncommitted changes, configuration, toolchain and build environment. Otherwise let Xcode perform the incremental build. Stabilize the artifact until all installs finish. Measure build and the second `-showBuildSettings` invocation separately. Compare default parallelism against `-jobs 2` and `-jobs 4` under actual contention.
* **Avoid launching twice.** Offer a build → install → capture operation that launches directly into the first variant with the requested arguments. Today `run_app` launches, then [capture](../Sources/LeanSimCore/Capture.swift#L95) immediately relaunches. Both paths also explicitly terminate before [launch already requests termination](../Sources/LeanSimCore/Diagnostics.swift#L99). Remove redundant commands after checking relaunch semantics.
* **Resolve once.** For V variants on D devices, the normal MCP path issues **3V + D** inventory queries. [MCP access checks](../Sources/LeanSimMCP/Server.swift#L74) and [grouping](../Sources/LeanSimCore/Capture.swift#L70) each resolve every selector, then `bootIfNeeded` checks each group and cell. Twelve variants on three devices mean 39 inventories, including 24 serial lookups before parallel work. Resolve and authorize against one snapshot, pass the checked UDIDs through, and refresh on transitions or failure. Keep lease checks current. Verify call counts with a fake command runner.
* **Wait for content.** The [capture loop](../Sources/LeanSimCore/Capture.swift#L107) sleeps two seconds even after its text predicate succeeds. Use a fixture-specific ready signal with a short visual stability check for asynchronous screens. Keep explicit delay overrides. Today, `--wait-for '…' --settle 0` is worth trying on static fixtures. Confirm that variants with omitted settings start from a defined baseline, since the current code restores settings only at the end of the group.
* **Bound response size.** [MCP capture](../Sources/LeanSimMCP/Server.swift#L300) rereads every PNG and collects base64 previews into one reply. Offer paths and metadata by default for large batches, with selected previews on demand. Count encoded bytes and peak server memory. Apply similar bounds to [logs](../Sources/LeanSimCore/Diagnostics.swift#L137), which read and split entire files before taking the requested tail.

### 5. Keep the compact screen and make waits reliable

A [ref tap](../Sources/LeanSimCore/AgentLoop.swift#L117) reads a fresh tree to relocate the target, sends input, then usually reads at least two more trees around a 300 ms sleep. Keep target validation. Reuse the first matching launch tree as the first settle sample, parse each AXe response once, and offer an optional expected element or destination on actions. Two equal snapshots can both be the old screen. Bind refs to the lease and screen generation so a second client cannot silently change what `e1` means.

Fix tail latency first. [The four-second settle loop](../Sources/LeanSimCore/AgentLoop.swift#L103) gives individual reads 15 seconds and returns the last screen without signalling an unsettled timeout. Pass the remaining budget down as [waitForTree](../Sources/LeanSimCore/UITree.swift#L32) already does. Distinguish “input sent, result uncertain” from “input never sent” so an agent does not retry a purchase or submission. Skip crash-report polling for known intentional exits. Measure real AXe startup separately before investing in a resident bridge.

## How I would validate the changes

| Question | Experiment | Decision metric |
|---|---|---|
| How many agents fit? | Replay a fixed edit, build, install, launch, verify and capture task with one, two and three agents. Compare a shared build with independent builds. Include an editor and the usual agent processes. | Correct tasks per minute, p95 task time, pressure duration, swap-out rate and a fixed host responsiveness probe |
| Can we return earlier? | Alternate strict and early access on ready slots. Exercise first install, keyboard, permission prompt and a WebKit view. Include a slow loading fixture. | Time to first verified content, wrong-screen rate, missed alerts and surviving late jobs |
| Does the pool recover? | Concurrent status, acquire, release, worker death and restart. Inject missing overrides and unavailable host metrics. | No lost leases, stale completions, overlapping heavy boots or cross-session data |
| Are the results sustainable? | Repeat a capture and interaction cycle for 30 minutes, return Home, release and measure recovery. | Footprint and process deltas by phase, host CPU, swap traffic, free disk and time to return to baseline |

Use monotonic timestamps for queue entry, lock wait, boot start, bootstatus, profile repair, AX readiness, late-job cleanup, build, install, first verified frame and clean release. Record toolchain, runtime build, template generation, host load and failure reason. Keep cold provisioning separate from warm reuse. Alternate order, report individual trials for small samples and collect at least 30 warm repetitions per configuration before interpreting p95. Include failures and retries in throughput. Sample cheap host counters every second and take expensive footprint snapshots at phase boundaries. Compare instrumented and uninstrumented timings.

Two groups of measurement fixes should precede another trim search.

* [FootprintMeter](../Sources/LeanSimCore/Memory.swift#L57) can return the full PID count with a partial sum. Report coverage, retry incomplete samples within a bounded budget and exclude incomplete comparisons. Use exact byte output as in the [per-process study](per-process-memory.md). [Idle CPU](../Sources/LeanSimCore/Smoke.swift#L280) subtracts two totals over changing process sets. An exiting process can cancel the CPU of a spinning survivor. Sample per-process deltas using PID and start time, track churn, and flag short-lived work missed between samples.
* [Smoke](../Sources/LeanSimCore/Smoke.swift#L119) nests widget, Settings, keyboard, Safari and app checks inside the quiet check. A busy device skips them and a successful quiet timing includes later tests. Move them out, verify the idle gate separately before and after activity, and run the final profile through the production boot path. [Trim](../Sources/LeanSimCore/Trim.swift#L195) intentionally uses raw boot and accepts functional passes even when measured footprint rises. Retain that for discovery, then rank confirmed candidates by repeated savings on real workloads.

**What I would defer.** Further dyld work, a smaller default phone and another broad daemon sweep. In the [constant-data sample](per-process-memory.md), 847 of 851 MiB were already compressed or swapped. Even a large change there has an uncertain effect on responsiveness. Reopen profile work when repeated traces identify specific extra processes that persist after the agent's task. Keep category-specific functional tests and the quiet check as release gates.
