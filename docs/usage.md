# Using leansim

The full reference for the CLI, profiles, the pool, checkpoints and the MCP server. For what leansim is and why it exists, start with the [README](../README.md).

## Build

Use macOS 14 or later, Swift 6, a full Xcode with an installed iOS Simulator runtime, and Homebrew. Tested with Xcode 27.2 and 27.3, iOS 27.2 and 27.3, and AXe 2.3.0.

```sh
brew tap cameroncooke/axe
# If Homebrew requires explicit trust, review the formula first.
# brew trust --formula cameroncooke/axe/axe
brew install axe
swift build -c release -j 2
.build/release/leansim --help
```

At runtime leansim honors `DEVELOPER_DIR`, then checks `xcode-select -p`, then searches `/Applications/Xcode*.app` by bundle version. It sets `DEVELOPER_DIR` on every xcrun and AXe invocation. If the active developer directory only has Command Line Tools, set `DEVELOPER_DIR` to your full Xcode's `Contents/Developer` before building. AXe is needed only for input and accessibility. It is located via PATH, /opt/homebrew/bin or /usr/local/bin.

## CLI

Run `leansim help <command>` for options. Each simulator command accepts `--json` for machine-readable output. Use a UDID or an exact, unique name. Ambiguous names fail. The following example uses the standard iOS 27.3 runtime identifier to distinguish it from the iPhone Duo variant.

```sh
(
set -e
sim=.build/release/leansim
"$sim" list --json
id=$("$sim" create "leansim-test-$(uuidgen)" --model "iPhone 18 Pro" --runtime com.apple.CoreSimulator.SimRuntime.iOS-27-3)
cleanup() {
    "$sim" shutdown "$id" || true
    "$sim" delete "$id"
}
trap cleanup EXIT
"$sim" boot "$id"
"$sim" launch "$id" com.apple.Preferences -- -AppleLanguages '(en)'
"$sim" wait-for "$id" --text General --timeout 60
"$sim" tap "$id" --label General
"$sim" wait-for "$id" --id com.apple.settings.general.about
"$sim" ui-tree "$id" --json
"$sim" screenshot "$id" general.png --scale 0.5
)
```

Use repeated `--env KEY=VALUE` options before `--` when launching an app. Launch arguments follow `--`. Every leansim launch, `run-app` included, ends a running copy of the app first so the arguments apply. It also captures the app's stdout and stderr, which plain `simctl launch` discards. `leansim logs <device> <bundle>` shows them since that launch, along with os_log messages sent from inside the app bundle and any faults. `--all` keeps every os_log message of the process, `--lines` caps each stream (default 100) and `--since` sets a window in seconds instead. Simulator noise printed by every app is dropped. `leansim crash-report <device> [--bundle id]` summarizes the newest crash from that device in `~/Library/Logs/DiagnosticReports`: the exception, the message (fatal error, assertion or exception reason) and the crashed thread's frames, with the app's own frames marked `›`. `leansim alert <device> [--wait s] [--button label|ref]` reads or answers a system or app alert. A label matches exactly, or as the only button containing it, ignoring case. Tap and swipe coordinates are points. Waits match a case-insensitive text substring or an exact accessibility id.

`leansim screen <device>` prints the settled screen with one line per element. Elements you can act on get a ref such as `e3`. Pass it to `tap --ref e3` or `type --ref e3 "text"`, and either prints the next settled screen. A screen is 0.6–2 KB, where `ui-tree` returns 240–310 KB. Layout groups, text repeated inside a control, scroll indicators and keyboard keys are dropped, and so is anything under a sheet or other window above it. The last screen is cached per device beside the pool registry. A ref is found again by role, label, id and occurrence on a fresh read, so a moved element is still hit, and a vanished one fails with the current screen. A screen counts as settled when two reads 0.3 s apart match, up to 4 s. `tap --label` resolves the label on that same screen: an exact match among elements with refs, then one equal ignoring case and accents, then the only one containing it, then text with that exact label. So a button whose own text repeats its label is one match, not two. Several different matches fail and list their refs.

`tap --ref e3 --hold 1` is a long press, for example to open a context menu or edit the Home Screen. Before a tap by ref or label, leansim checks where the element is. If it has moved since the last screen, as in a list that is still scrolling, or isn't there yet, the tap waits until it stands still, up to 5 s. A tap on an id or label that isn't found reports that nothing was sent.

Some views belong to another process: the Health permission sheet, a widget's settings, the photo picker, the share sheet and web pages. The app's accessibility tree omits them, so leansim checks three points of every screen, and when another process answers it reads that view point by point. The screen then has a line saying so. Its elements get refs like any others, but small items can be missing. The check adds about 0.1 s to an ordinary screen, and reading such a view takes 2–3 s. If nothing answers there, the screen carries a warning to look at a screenshot. This needs an AXe version with `axe serve` (2.3.0 has it). `ui-tree` remains the app's own tree.

## Profiles and smoke tests

A profile targets one exact runtime identifier. For example, save this as `mail.json` in your working directory.

```json
{
  "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-27-3",
  "tiers": {
    "safe": ["com.apple.email.maild"],
    "aggressive": ["com.apple.icloudmailagent"]
  },
  "categories": {
    "mail": {"description": "Mail and iCloud Mail", "labels": ["com.apple.email.maild", "com.apple.icloudmailagent"]}
  },
  "defaults": [
    {"domain": ".GlobalPreferences", "key": "AppleLanguages", "type": "array", "value": ["en"]}
  ],
  "notes": {"com.apple.email.maild": "Only for tests that can run without Mail."}
}
```

Aggressive includes safe. Defaults accept `bool`, `int`, `string` and arrays of strings. Apply and reset operate on a booted device. Apply reports missing labels, records ownership in the simulator, and disables and boots out loaded jobs. Reset re-enables only managed overrides. Defaults persist. Reboot after reset to reload services.

Profiles can optionally group every tier label into exactly one category. List them with `profile categories --profile profiles/ios-27.3.json`. Repeat `--enable` on apply to keep features available, e.g. `--enable widgets --enable notifications` for iOS 27.2 and 27.3. `--enable` also takes one service from the profile, e.g. `--enable com.apple.healthd` or just `--enable healthd`, which keeps much less running than its category. Each apply replaces the selection and re-enables previously managed labels in the selected groups, even across tiers. Reboot to reload jobs that were already booted out. Enabling widgets leaves the Home Screen layout unchanged.

```sh
sim=.build/release/leansim
"$sim" profile categories --profile mail.json
"$sim" profile apply "$id" --profile mail.json --tier aggressive --json
"$sim" profile status "$id"
"$sim" shutdown "$id"
"$sim" smoke "$id" --json
"$sim" profile reset "$id"
```

Use a disposable simulator. Smoke boots it if necessary, sets English (US) and reboots if the locale changed. It checks the Home Screen, SpringBoard PID stability, a widget, Settings, keyboard input and Safari. The keyboard check creates a uniquely named text replacement in Settings, searches for `keyboard`, verifies the matching row and removes it. A failed check may leave the shortcut named in its diagnostic. On iOS 27.2 and 27.3, Safari opens via its start-page URL before navigating to `about:blank`. Set `LEANSIM_SMOKE_APP` to a simulator .app path to add an install, launch and 10-second liveness check. Failures return a nonzero exit status.

On a device in another language with `chronod` running (`--enable widgets`, or the service alone), the switch to English makes `chronod` open dozens of stock widget extensions. The idle check can fail while they start, and they hold several GB until the next reboot. Run smoke again, or reboot the device before you measure memory.

## Trim search

Prime a fresh base by booting it, waiting about 120 seconds for first-run work to settle and shutting it down. Keep it shut down during the search. Supply distinct launchd labels, one per line or in a JSON string array.

```sh
"$sim" trim search --base "$id" --candidates candidates.txt --out results.json
```

Each trial uses a fresh clone, applies the selected labels, reboots, measures memory idle 90 seconds after boot (the same window as the [baseline](baseline.md)), then runs smoke. The stock control is the first trial. On failure the search splits the batch, testing each half together with the labels already accepted. This finds a working set in input order. Interactions can make a different order produce a different set.

Run the same command to resume. The JSON checkpoint includes `search.accepted`, `search.rejected` with failing check and reason, `memoryBeforeBytes`, `memoryAfterBytes`, and per-trial timings and process counts. Keep the base, candidates and optional app unchanged. Only one clone runs at a time. Resuming cleans up any interrupted trial before starting the next one. See the [eight-label demo](phase2-harness-demo.md) for the transcript and timings.

## Templates and the pool

A template is a lean device, primed once and kept shut down. Pool slots are made from it and lent to agents. A slot keeps its UDID for life because launchd_sim stores its overrides by UDID, outside the device's files, so a slot gets them once and stays lean.

```sh
R=com.apple.CoreSimulator.SimRuntime.iOS-27-3
"$sim" template create --model "iPhone 18 Pro" --runtime $R --profile profiles/ios-27.3.json   # ~6 min
"$sim" pool prewarm --model "iPhone 18 Pro" --runtime $R --count 2   # optional, ~60 s per slot
id=$("$sim" pool acquire --model "iPhone 18 Pro" --runtime $R --owner me --json | jq -r .udid)
"$sim" pool list --memory
"$sim" pool release "$id"
```

`template create` boots, applies the profile (aggressive by default), clears Home Screen widgets unless `--enable widgets`, boots lean, primes for 300 seconds and fails if the device still uses 0.5 cores or more. Make one template per model, runtime and set of `--enable` values. Adding services to a profile leaves existing templates working, but their slots lose the fast reset until the template is refreshed. Acquire matches on all three. If there is no match, the error lists the templates that exist for that runtime.

A template takes the Mac's language unless you pass `--locale en-US`, and its slots inherit it. `--refresh` keeps the language the old template was given, unless you pass another. `pool acquire --locale en-US` sets the language for one session, before the boot. With `chronod` enabled, prefer the template: after a language change, `chronod` opens dozens of widget extensions that hold several GB until the next reboot.

If an older template has a persistently elevated footprint, repeat its creation command with `--refresh`. A replacement becomes active only after priming. The previous template and slots remain on disk and keep their leases. See the [pool study](pool-investigation.md). Update all clients together before using new registry features.

A ready slot boots without copying data. A new slot is reset like a used one before you get it: leansim writes its service overrides where launchd reads them (`/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist`), boots it once to migrate the copied data, saves its baseline, then boots it for you. The pool checks host capacity before provisioning and again at boot. Its default minimum available memory is 20%. It is 50% for a new slot if the template's own file is missing or incomplete, because the first boot could then be stock (about 9 GB). Normal boots require normal memory pressure and 2 GiB of disk headroom. Each user has one boot permit across CLI and MCP processes, with a 120 s queue timeout. Shutdown and status can proceed during another slot's boot. Status never prunes the registry. A temporarily missing device appears as `Missing`.

A slot's data starts as a copy of its template's, which contains absolute paths into the template. Before the first boot, leansim points the app registry, links and system records at the slot, so stock apps such as Safari don't share the template's files. `leansim clone` does the same.

Versions before 22 December 2026 didn't do this. Stock apps in every slot read and wrote the template's data, so refresh templates made with them (`--refresh`) and release their slots once.

Release discards the session's app data, settings, named checkpoints, screen refs and captured launch logs. For a full reset, which a new slot gets when it is made, leansim clones the shut-down template onto the slot, boots once to migrate, shuts down and saves a private baseline under `baselines/<UDID>`. Later releases can restore that baseline without booting. The fast path requires unchanged overrides at release and a matching profile, template, runtime build and toolchain. A slot released while already shut down takes the template path. Saving a baseline requires 10 GiB free. Space use grows as the APFS clones diverge.

With `--background` (the MCP default), release returns after shutdown and launches `pool settle`. Its log is `settle.log` beside the registry. If a matching slot is resetting and no other idle slot is available, retry after the reset. Run `pool settle` to recover an interrupted boot or reset. A live worker holds an exclusive per-slot lock. `--delete` removes a released slot. `template delete` removes the template and its idle slots. Keep the registry (default `~/Library/Application Support/leansim`, override `LEANSIM_STATE_DIR`) on the simulator's APFS volume.

MCP `acquire` accepts optional `early_access: true`. The call waits for a readable Home Screen after override repair. It returns `cleanup: pending` while the MCP process finishes checking late jobs and retains the boot permit. Keep the server alive. Inspect `pool` for `verified` or `degraded`. A server exit can interrupt cleanup. For a degraded slot, release and reacquire normally. Use default strict acquisition for memory measurements.

Any `leansim boot` restores lost overrides before booting. That covers a plain `simctl clone` of a lean device and a device whose overrides CoreSimulator forgot. If launchd ignores the file, leansim disables the services after booting and reboots once. A clone boots lean the first time, but the processes that migrate its data stay resident (about 1.7 GB in total), so reboot it once before measuring memory. Booting a new clone with `simctl` or Simulator.app instead gives a stock device.

## Checkpoints

Save a setup once and return to it on the same device. For example, after importing sample data, run the following commands with `D` set to the simulator UDID.

```sh
leansim checkpoint save "$D" imported
leansim checkpoint list "$D"
# Exercise the app, then discard changes made since the checkpoint.
leansim restore "$D" imported
leansim launch "$D" com.example.app
leansim checkpoint delete "$D" imported
```

Save shuts down a running device and boots it again. Restore replaces the entire data directory, including installed apps, preferences and files, then boots by default. Relaunch the app after the cold boot. Both operations take about 20 s on a running device. Pass `--no-boot` to leave it off. Save accepts `--replace` to overwrite an existing name. Omit the device on `checkpoint list` to see all checkpoints.

Checkpoints share APFS blocks under `$LEANSIM_STATE_DIR/checkpoints/<UDID>` (default `~/Library/Application Support/leansim/checkpoints/<UDID>`). Keep the state directory on the same APFS volume as the simulator. Pool release and device deletion through leansim remove that device's checkpoints.

## MCP

Register the release binary with Claude Code using its absolute path in place of `<path>`.

```sh
claude mcp add leansim -- <path>/leansim mcp
```

From the package directory the equivalent command is `claude mcp add leansim -- "$PWD/.build/release/leansim" mcp`. The server uses the official Swift MCP SDK and talks only over stdio. No client configuration is changed by building or running it.

**What the server may touch.** By default, tools act only on simulators leansim created: devices made with `leansim create`, `leansim clone`, MCP `create_lean_device` or `clone`, and pool templates and slots. Any other simulator is refused with a message naming the two ways in: `leansim adopt <device>` adds one device, and `leansim mcp --allow-any-device` lifts the limit for that server. `run_app` and `capture` check every device they are given.

**Trust.** `run_app` runs `xcodebuild` on the project path it is given, including that project's build phases and scripts, with your user's permissions. `install_app` installs any `.app` path. Register leansim only with agents you would let run `xcodebuild` in your projects.

| Group | Tools |
| --- | --- |
| Lifecycle | `list_devices`, `create_lean_device`, `clone`, `boot`, `shutdown`, `erase`, `delete`, `memory` |
| State | `checkpoint`, `restore` |
| Services | `profile` |
| Pool | `acquire`, `release`, `pool` |
| Apps | `install_app`, `launch`, `terminate`, `uninstall`, `open_url`, `logs`, `crash_report` |
| See | `screen`, `screenshot`, `ui_tree`, `wait_for` |
| Act | `tap`, `swipe`, `type`, `button`, `alert` |
| Setup | `set`, `permission`, `app_data`, `reset_app` |
| Build and review | `run_app`, `capture` |

Omit `device` on `list_devices` to see all devices. For `create_lean_device`, supply the new name as `device`, plus `model` and `runtime`. Omit `profile` for stock, or pass a JSON profile path on the server host and an optional `tier` of `safe` (default) or `aggressive`. Profiled creation boots, applies the profile and shuts down. If any label is missing, creation reports the error and removes the new device. For `clone`, supply the source as `device` and the destination as `name`. Both creation tools return the new UDID. The `memory` tool includes total footprint and the 25 largest processes.

Use `profile` with `action: "categories"` and a profile path to list groups without a device. For `apply`, supply the device, profile path and optional `tier` and `enable` array, e.g. `"enable": ["widgets", "notifications"]`. Profiled `create_lean_device` accepts the same array. The `status` and `reset` actions only need a device.

`acquire` takes `model`, `runtime`, `owner` and an optional `enable` array, and returns the session with its UDID and a `lease`. Without a matching template it fails and names the `template create` command. `release` takes the device, the `lease` and an optional `delete`, and returns in seconds while the reset runs in the background. `pool` lists templates and slots, plus free host memory, and `measure: true` adds footprint and process count for booted slots. Destructive tools on an acquired slot (`erase`, `delete`, `restore`, `profile`, `checkpoint`, `uninstall`, `reset_app`) also need `lease`. Slots acquired with the CLI can be released with `leansim pool release` without one.

Call `checkpoint` with `device` and `name` to save. Use `replace: true` to overwrite, `action: "list"` to list without a name, or `action: "delete"` with a name to delete. Call `restore` with the same `device` and `name`.

The CLI accepts `run-app --jobs 2 --no-launch` and MCP accepts `run_app` with `jobs: 2` and `launch: false` for build → install → capture. Builds sharing DerivedData serialize through installation. At most two builds run concurrently. MCP `capture` accepts `previews: false` for paths only. With `wait_for_text` (CLI `--wait-for`) capture checks for matching consecutive PNGs for about two seconds after the text appears. An explicit `settle` delay replaces frame matching. Without either option capture waits two seconds.

For a transition, give MCP `tap`, `type`, `button` or `swipe` an `expect_id` or `expect_text`. CLI `tap` and `type` support `--expect-id` and `--expect-text`. Check the returned warning when the deadline expires. If an input may have been delivered, read the screen before retrying.

Agents should read with `screen` and act by ref. `launch`, `open_url`, `tap`, `type`, `swipe` and `button` return the settled screen. `launch` first waits until the launched pid is in front, or until an alert appears. When the app in front changes, the reply starts with a `note:` line. If that app exited with a fresh crash report, the note says it crashed, with the exception, and points to `crash_report`. An alert is listed at the top of the screen. `alert` reads it, waits up to `wait` seconds for one, or answers it with `button`. Permission buttons carry language-independent ids such as `kTCCServiceAddressBook-deny-button`. `logs` and `crash_report` match the CLI commands. `screen` with `screenshot: true` adds a PNG.

Setup tools replace taps through Settings. `set` takes any of `appearance`, `content_size`, `increase_contrast`, `reduce_motion`, `locale` (e.g. `en-US`), `status_bar` (`clean` or `clear`) and `location` (`lat,lon` or `clear`), and lists what changed. A locale change writes `AppleLanguages` and `AppleLocale` and reboots, which takes about 30 s. To avoid it, set the language on the template or in `acquire`. Apps see reduce motion when they are relaunched. `permission` grants, revokes or resets a `simctl privacy` service, camera included, and may terminate the app. Notifications cannot be preset, so answer their prompt with `alert`. `app_data` works in the app's container (`data` by default, `app`, or an app group id): `path`, `list`, `read` (plists as XML, SQLite as its tables), `write`, `defaults` (read all, one `key`, or write `key`, `value` and `type` through cfprefsd), and `sql` (one read-only SELECT through the SQLite library, JSON rows, at most 5,000 rows and 30 s; ATTACH, file functions, extensions and writing pragmas are refused). Paths are relative and cannot leave the container, symlinks included. `reset_app` terminates the app, empties its data container and preferences, and resets its permissions, so its next launch is a first launch with the same install. `groups` also empties its app group containers. `keychain` resets the whole device's keychain, because simctl cannot reset one app's items. The CLI has the same commands: `set`, `permission`, `app-data` and `reset-app`.

MCP screenshots return PNG image content. The default `scale` is 0.5 over MCP and 1 on the CLI. Set it to a fraction above 0 and at most 1. A supplied `path` saves the identical PNG on the server host. It must end in `.png`, its folder must exist, and an existing file there is overwritten only if it is already a PNG. Use an absolute path when the server's working directory is unknown.

## Verify

```sh
swift test -j 2
LEANSIM_INTEGRATION=1 swift test -j 2
swift build -j 2
python3 scripts/phase1-demo.py
```

The gated test and [recorded MCP demo](phase1-demo.md) each create and clean up one iPhone 18 Pro on iOS 27.2. Run them sequentially. The demo regenerates the transcript and saves the UI trees and PNG in `.build/`.
