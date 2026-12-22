# One real app on a 16 GiB Mac mini

21 December 2026 · M6 · iOS 27.3 · iPhone 18 Pro

This study asks how little an app with many system features can run on. The app uses HealthKit, WidgetKit, App Intents, the share sheet and CloudKit. It is unnamed here. In the samples, its processes appear as `App` and `AppWidgetExtension`.

**Keep the services your app needs on, not whole categories.** This app needs six: `healthd`, `chronod`, `linkd`, `siriactionsd`, `sharingd` and `cloudd`. The five categories used in the first comparison restored 48 services and still left the share sheet blank.

```sh
F=(); for s in healthd chronod linkd siriactionsd sharingd cloudd; do F+=(--enable com.apple.$s); done
.build/release/leansim template create \
  --model "iPhone 18 Pro" --runtime com.apple.CoreSimulator.SimRuntime.iOS-27-3 \
  --profile profiles/ios-27.3.json --tier aggressive "${F[@]}"
```

Pass the same model, runtime and `${F[@]}` to `pool acquire`. The template leaves the Home Screen without widgets. Your app's can be added as usual.

## Six services against five categories

Footprint in MiB, with process counts in brackets. Both start without the stock Home Screen widgets. "Used" means after every check below and a reboot, with one of the app's widgets on the Home Screen.

| State | Five categories | Six services | Change |
|---|---:|---:|---:|
| Idle | 4,091 (109) | 1,820–1,869 (60–61) | −54% to −56% |
| App just installed and open | 5,256 (136) | 2,199–2,819 (74–82) | −46% to −58% |
| Used, idle | 4,431 (114) | 1,960–2,005 (63–64) | −55% to −56% |
| Used, app open | 4,630 (117) | 2,117–2,162 (66–67) | −53% to −54% |

The five-category column is one device. The other is a directly profiled device and two runs of one pool slot, reset between them ([samples](../measurements/app-services-ios-27.3.tsv)). Idle CPU was about 0.01 cores in both. The wide range after installing is News widgets and Fitness helpers that `chronod` woke in one run out of two. A reboot clears them.

**A brand-new slot can start larger.** On its first use, `chronod` may have about 20 stock widget extensions open. Three new slots measured 1,803, 3,362 and 3,738 MiB. A fourth, made after leansim began correcting copied paths ([usage](usage.md#templates-and-the-pool)), measured 1,942 MiB. After one release and reacquire, or one reboot, slots measured 1,792–1,932 MiB. Later the same day, leansim began resetting new slots before handing them out. One made that way measured 1,915 MiB.

| Check | Five categories | Six services |
|---|:---:|:---:|
| Onboarding, sample content, relaunch | pass | pass |
| 94 of the app's tests, including 112 live HealthKit queries | pass | pass |
| Run one of the app's actions in Shortcuts | pass | pass |
| Add, configure and tap a widget; an edit in the app reaches it | pass | pass |
| Export an image through the share sheet into Photos | **fail** | pass |
| iCloud status reads No Account, with no error | pass | pass |

**Each service is needed.** I removed `linkd`, `siriactionsd` and `chronod` one at a time. The others come from candidates that lacked them.

| Without | What breaks |
|---|---|
| `healthd` | Live HealthKit queries |
| `chronod` | The app is missing from the widget gallery |
| `linkd` | The app is missing from Shortcuts. A widget stays a grey placeholder with no configuration picker |
| `siriactionsd` | The app is missing from Shortcuts. The widget's picker works, but the widget stays a grey placeholder |
| `sharingd` | The share sheet opens but never fills in |
| `cloudd` | iCloud reports "temporarily unavailable" instead of No Account |

**18 services joined the aggressive tier**, so every device on this profile benefits. Most start when an app is installed or opened (`nanotimekitcompaniond`, `coreidvd`, `videosubscriptionsd`) or once Health holds data (`healthappd` and its `WorkoutKitXPCService`, 240 MiB). With nothing re-enabled, the profile disables 127 services, passes every smoke check and idles at 1,349 MiB with 53 processes. The iOS 27.2 profile is unchanged.

### Limits

- **iCloud sign-in and sync are untested.** They probably need `--enable accounts` as well.
- Remote push, long background delivery, Siri by voice, Focus and on-device model features are untested.
- **Changing the device language costs a second reboot.** `chronod` then opens about 36 stock widget extensions. The slot held 4.6–5.4 GiB for at least seven minutes, until the next reboot. Set the language, reboot, wait 20 seconds and reboot again.
- Turning off the stock widget extensions with `pluginkit -e ignore` doesn't help. `chronod` starts them anyway.

## First comparison: five categories, minimal and stock

This earlier study chose the five categories above: `health-fitness`, `widgets`, `accounts`, `notifications` and `siri-intents`. It kept the stock Home Screen widgets and didn't test the share sheet. The profile then had 109 services.

All memory figures are MiB. Each pair gives idle, then the app open.

| Configuration | Footprint | Resident dirty | Processes | Tests passed |
|---|---:|---:|---:|---:|
| Minimal, 109 disabled | 1,379 / 2,178 | 1,343 / 2,117 | 54 / 78 | 93 of 94 |
| Five categories, 61 disabled | 4,562 / 6,329 | 3,448 / 3,608 | 118 / 152 | 94 of 94 |
| Stock | 10,484 / 11,351 | 2,220 / 2,081 | 232 / 251 | 94 of 94 |

The app's own process accounted for 40, 53 and 56 MiB respectively. Stock's lower resident dirty count coincided with much more compressed or swapped memory. These measurements cannot establish the amount of free RAM a profile will recover.

- **Minimal** failed the live HealthKit test with Cocoa error 4099 because `com.apple.healthd.server` could not be found. The app was missing from Shortcuts and the widget gallery. The other 93 tests passed, including tests that exercise logic in isolation.
- **Stock and five categories** passed the live HealthKit test, showed the app's actions in Shortcuts and rendered its widget preview.

### Method

The same app and test bundle, built with Xcode 27.3, ran on all three devices. I created an iPhone 18 Pro, waited for initial migration, shut it down and cloned it twice before installing the app. The original served as the stock control. Only one simulator ran at a time.

For each device I booted, applied the profile if applicable, waited 30 seconds, shut down and booted again. Minimal also had its Home Screen widgets cleared, as in normal template creation. The other two kept the default widgets. I sampled at 60 seconds after the second boot returned and again 15 seconds after launching the freshly installed app. These are single observations of young devices. Background indexing and widget activity can change the results.

The [six samples](../measurements/app-categories-ios-27.3.tsv) include every process under launchd_sim. The footprint includes compressed and swapped memory and may double-count shared pages. Resident dirty memory is the portion still in RAM at that instant. The change between samples includes system services and is a poor estimate of the app's own allocation.
