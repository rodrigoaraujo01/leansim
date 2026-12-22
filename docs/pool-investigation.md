# Why the pool used more memory

21 December 2026 · Mac mini M6, 16 GiB · macOS 27.2.1 · Xcode 27.3 · iOS 27.3 (24C64) · iPhone 18 Pro

**The higher footprint followed the template in this experiment.** At 120 seconds, the pool slot made from a freshly primed device was within 4 MiB of that same device booted directly. A slot made from the December 16 template was 1,251 MiB larger. Both templates used the aggressive profile with no categories re-enabled.

| Boot path | At return | +30 s | +120 s | Processes at +120 s |
|---|---:|---:|---:|---:|
| Fresh direct | 1,348 MiB | 1,347 MiB | 1,382 MiB | 53 |
| Fresh template → pool | 1,348 MiB | 1,347 MiB | 1,386 MiB | 54 |
| December 16 template → pool | 2,308 MiB | 2,551 MiB | 2,637 MiB | 94 |

Sources include [per-process samples for the fresh device and its slot](../measurements/pool-investigation-ios-27.3.tsv) and [the previous investigation's slot B](../measurements/performance-review-ios-27.3.tsv). Each row represents one boot with repeated observations. The historical [model study](../measurements/models-ios-27.3.tsv) reported 1,441 MiB for the same model.

## Method and limits

I ran the original release executable from before these changes. I created a fresh device, booted it stock, applied the aggressive profile, shut it down, removed widgets, booted lean and primed for 300 seconds. I shut it down and warm-booted it for the direct measurements. I then used that same shut-down device as the template in a temporary registry, acquired a new slot, released it synchronously and reacquired it. Another ordinary reboot without a data swap measured 1,381 MiB at return. Only one simulator was booted at a time. Each measurement covered the full PID count. The original meter parsed rounded units, so the small difference between the two fresh paths is unimportant.

The older template's slot had processes including healthappd, knowledgeconstructiond, merchantd, nebulad and imageplaygroundd. Those names were absent in both fresh 120-second samples. The older slot was quiet and reported all 109 managed overrides. This suggests checking which additional services are triggered by the saved state before disabling more services. The experiment cannot separate elapsed time, first-boot conditions, toolchain history or other template-specific state. The same Xcode and pool code produced the lean result with a fresh template.

**Later finding, 22 December 2026.** Copied data kept absolute paths into the template, so stock apps and some system services in every slot wrote to the template's files. A template therefore changed with use, although it was never booted. The December 16 template had files modified by slots on December 21. This is a likely contributor to its larger footprint, but I didn't rerun the comparison to confirm it. leansim now corrects the paths before a slot's first boot.

## How to use this result

Check a ready, idle slot with `leansim memory <UDID>` at return and 120 seconds later. Compare devices with the same categories and runtime. If the older pool is consistently heavier, use `template create --refresh` with the same model, runtime, profile, tier and enabled categories. It primes another device, then switches future acquisitions to it. The old devices still occupy disk and appear in `template list` as retired. Active leases remain valid. Use the old template's explicit UDID for any later manual deletion. Keep all clients on the same leansim version so that they understand the new registry fields.

To repeat the comparison with the current version, build release and run `python3 scripts/pool-study.py > my-pool.tsv`. This uses the normal template creation command, including its quiet check. It samples the last reboot for the full 120 seconds and uses byte precision. Repeat with different template ages before setting any automatic expiry policy.

## New release smoke run

Using a temporary registry and a disposable slot from the older template, I ran the revised release binary over MCP and the CLI. The first acquire took 48.10 s. A synchronous release took 35.44 s to migrate and save the private baseline. With early access enabled the next acquire took 5.21 s. I installed the one-label app, launched it, verified its text and captured light and dark PNGs with previews disabled. Cleanup reported verified. The footprint at that point was about 3,000 MiB.

The next synchronous release took **4.83 s**. The private baseline remained, and the host-side screen and app records were gone. Reacquiring with early access took **4.52 s**. I verified that the app was absent from the installed apps list and deleted the disposable slot and baseline. This tests one reuse cycle. It does not establish repeated-cycle reliability, full isolation across every app service, or how many concurrent builds fit.
