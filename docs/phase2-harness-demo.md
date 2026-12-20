# Phase 2 harness demo

On December 15, 2026, the iPhone 18 Pro running iOS 27.2 passed smoke with the first six labels disabled. BackBoard and SpringBoard each failed the Home Screen check when tested separately with those six. The search measured **12,616.0 MiB before and 12,216.2 MiB after**, a reduction of 399.8 MiB (3.2%).

## Setup

I used Xcode 27.2, AXe and the debug CLI, headlessly on the 16 GB Mac. I created a dedicated base, set English (US) on its first boot, let it settle for 120 seconds and shut it down. The search only booted one temporary clone at a time. Each trial cloned the base, booted, applied the batch and rebooted. The stock control followed the same sequence with an empty batch. I left `LEANSIM_SMOKE_APP` unset for this comparison.

```sh
export DEVELOPER_DIR=/Applications/Xcode-27.2.0.app/Contents/Developer
sim=.build/debug/leansim
id=$(xcrun simctl create leansim-test-base "iPhone 18 Pro" com.apple.CoreSimulator.SimRuntime.iOS-27-2)
xcrun simctl bootstatus "$id" -b
xcrun simctl spawn "$id" defaults write .GlobalPreferences AppleLanguages -array en
xcrun simctl spawn "$id" defaults write .GlobalPreferences AppleLocale -string en_US
sleep 120
xcrun simctl shutdown "$id"
cat > .build/phase2-candidates.txt <<'EOF'
com.apple.email.maild
com.apple.icloudmailagent
com.apple.ScreenTimeAgent
com.apple.intelligenceflowd
com.apple.calaccessd
com.apple.sharingd
com.apple.backboardd
com.apple.SpringBoard
EOF
"$sim" trim search --base "$id" --candidates .build/phase2-candidates.txt --out .build/phase2-trim.json
```

## Measurements

Labels are numbered in file order. The iteration time includes cloning, both boots, setup, smoke, measurement and cleanup. Each successful trial used the per-device sum of `phys_footprint` at 90 seconds after the second boot began. The [idle baseline](baseline.md) used a different workload. These runs also launched Settings, used the keyboard and opened Safari. Each set has one footprint sample, so the difference is an estimate. A failed Home Screen has no comparable workload to measure.

| Trial | Labels | Result | Smoke (s) | Iteration (s) | Processes | MiB |
| ---: | --- | --- | ---: | ---: | ---: | ---: |
| 1 | stock | pass | 64.2 | 111.5 | 277 | 12616.0 |
| 2 | 1, 2, 3, 4, 5, 6, 7, 8 | home | 1.5 | 33.6 | — | — |
| 3 | 1, 2, 3, 4 | pass | 55.4 | 115.6 | 272 | 12244.1 |
| 4 | 1, 2, 3, 4, 5, 6, 7, 8 | home | 2.0 | 36.0 | — | — |
| 5 | 1, 2, 3, 4, 5, 6 | pass | 58.4 | 118.2 | 271 | 12216.2 |
| 6 | 1, 2, 3, 4, 5, 6, 7, 8 | home | 1.2 | 30.5 | — | — |
| 7 | 1, 2, 3, 4, 5, 6, 7 | home | 1.2 | 29.1 | — | — |
| 8 | 1, 2, 3, 4, 5, 6, 8 | home | 1.4 | 27.1 | — | — |

The eight trials took 8 minutes 22 seconds in total. A second invocation with the completed checkpoint returned the same result immediately and left its SHA-1 unchanged. I then deleted the shut-down base with `xcrun simctl delete "$id"`.

The search keeps the accepted prefix when it evaluates the next batch. That is why several splits retest the same eight labels. The final two trials isolate the two failing services. The Home Screen check can fail early when launchd both lists a required service as disabled and omits it from the loaded jobs.

## CLI transcript

```text
Trial 1: stock
PASS home (9.5s) SpringBoard 27782, Home Screen icons present.
PASS springboard (20.3s) PID 27782 stable for 20s.
PASS widget (0.5s) Widget present on Home Screen.
PASS settings (6.1s) General row visible.
PASS keyboard (21.2s) Typed keyboard and found the matching Settings text replacement. Removed test row.
PASS open_url (6.5s) Safari displays about:blank.
Total 64.2s
111.5s, 12616 MiB
Trial 2: com.apple.email.maild, com.apple.icloudmailagent, com.apple.ScreenTimeAgent, com.apple.intelligenceflowd, com.apple.calaccessd, com.apple.sharingd, com.apple.backboardd, com.apple.SpringBoard
FAIL home (1.5s) com.apple.backboardd disabled and absent after boot.
Total 1.5s
33.6s, home: com.apple.backboardd disabled and absent after boot.
Trial 3: com.apple.email.maild, com.apple.icloudmailagent, com.apple.ScreenTimeAgent, com.apple.intelligenceflowd
PASS home (9.8s) SpringBoard 30367, Home Screen icons present.
PASS springboard (20.4s) PID 30367 stable for 20s.
PASS widget (1.0s) Widget present on Home Screen.
PASS settings (5.5s) General row visible.
PASS keyboard (13.0s) Typed keyboard and found the matching Settings text replacement. Removed test row.
PASS open_url (5.6s) Safari displays about:blank.
Total 55.4s
115.6s, 12244 MiB
Trial 4: com.apple.email.maild, com.apple.icloudmailagent, com.apple.ScreenTimeAgent, com.apple.intelligenceflowd, com.apple.calaccessd, com.apple.sharingd, com.apple.backboardd, com.apple.SpringBoard
FAIL home (2.0s) com.apple.backboardd disabled and absent after boot.
Total 2.0s
36.0s, home: com.apple.backboardd disabled and absent after boot.
Trial 5: com.apple.email.maild, com.apple.icloudmailagent, com.apple.ScreenTimeAgent, com.apple.intelligenceflowd, com.apple.calaccessd, com.apple.sharingd
PASS home (9.3s) SpringBoard 32597, Home Screen icons present.
PASS springboard (20.3s) PID 32597 stable for 20s.
PASS widget (0.8s) Widget present on Home Screen.
PASS settings (7.3s) General row visible.
PASS keyboard (14.1s) Typed keyboard and found the matching Settings text replacement. Removed test row.
PASS open_url (6.5s) Safari displays about:blank.
Total 58.4s
118.2s, 12216 MiB
Trial 6: com.apple.email.maild, com.apple.icloudmailagent, com.apple.ScreenTimeAgent, com.apple.intelligenceflowd, com.apple.calaccessd, com.apple.sharingd, com.apple.backboardd, com.apple.SpringBoard
FAIL home (1.2s) com.apple.backboardd disabled and absent after boot.
Total 1.2s
30.5s, home: com.apple.backboardd disabled and absent after boot.
Trial 7: com.apple.email.maild, com.apple.icloudmailagent, com.apple.ScreenTimeAgent, com.apple.intelligenceflowd, com.apple.calaccessd, com.apple.sharingd, com.apple.backboardd
FAIL home (1.2s) com.apple.backboardd disabled and absent after boot.
Total 1.2s
29.1s, home: com.apple.backboardd disabled and absent after boot.
Trial 8: com.apple.email.maild, com.apple.icloudmailagent, com.apple.ScreenTimeAgent, com.apple.intelligenceflowd, com.apple.calaccessd, com.apple.sharingd, com.apple.SpringBoard
FAIL home (1.4s) com.apple.SpringBoard disabled and absent after boot.
Total 1.4s
27.1s, home: com.apple.SpringBoard disabled and absent after boot.
Accepted: com.apple.email.maild, com.apple.icloudmailagent, com.apple.ScreenTimeAgent, com.apple.intelligenceflowd, com.apple.calaccessd, com.apple.sharingd
Rejected: com.apple.SpringBoard (home), com.apple.backboardd (home)
Memory: 12616 → 12216 MiB
```

## Runtime observations

- Both `launchctl print-disabled system` and `launchctl print-disabled user/foreground` showed the Mail override. A successful `bootout` could return while the old PID was still listed. The harness verifies persistence and checks for running jobs after reboot.
- The Settings root search returned “No Results” for `keyboard` even on an untrimmed probe. CoreSpotlight logged error −2001 and no available indexers. Smoke uses the local search under General → Keyboard → Text Replacement. It adds a unique shortcut, types `keyboard` into Search, matches the shortcut and phrase under Search results, then deletes the row.
- LaunchServices returned error 115 for direct `about:blank` and `data:` URLs. Smoke opens Safari’s registered `x-safari-https:` start page, types `about:blank`, checks it before submission and verifies the final address in Safari. No remote page is required.

## Additional verification

On a separate disposable iPhone 18 Pro, I used MCP `create_lean_device` with a two-label JSON profile and `tier=aggressive`. It returned a shut-down device. After boot, `profile status` listed both `com.apple.email.maild` and `com.apple.icloudmailagent` as managed and disabled. After `profile reset`, both lists were empty.

I shut it down and ran `smoke --json` with `LEANSIM_SMOKE_APP` pointing to a small SwiftUI simulator app built locally for this check. All seven checks passed in 89.4 seconds including locale setup. The test app `org.leansim.testsmoke` kept PID 36762 for the 10-second observation. I then shut down and deleted the device.
