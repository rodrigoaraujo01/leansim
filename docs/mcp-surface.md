# What the MCP should offer agents

Design notes, 2026-12-15, with build status added as tools landed.

## Where agents actually lose time

Watching agents drive a simulator, the cost is rarely the emulation. It is:

1. **Looking.** A raw AXe tree for one Settings screen is tens of KB of JSON; a screenshot is an
   image the model has to interpret. Most turns are spent re-reading the screen to find out what happened.
2. **Round trips.** tap → screenshot → tree → decide. Every action is three calls when it could be one.
3. **Not knowing it broke.** The app crashed or a permission alert appeared, and the agent keeps tapping
   coordinates on a screen that is no longer there.
4. **Acting out setup.** Long-pressing for a widget, digging through Settings for a language, tapping
   "Allow" on a prompt, typing test data into forms. Every one is slow, flaky and expensive in tokens.
5. **Getting back to a known state.** Reinstall, erase, re-onboard, re-import. Minutes per attempt.
6. **Seeing inside the app.** Logs, crash reports, the container, UserDefaults, the Core Data store.

So the surface is designed around those, in that order. The emulator stays Apple's; leansim's job
is to make each agent turn count.

## Design rules

- **Every action returns an observation.** `tap`, `type`, `swipe`, `launch`, `open_url`… return the
  screen after the action has settled: a compact tree (below), whether the app is still alive, and any
  system alert on screen. Screenshots only on request. One call instead of three.
- **A compact tree with refs.** Return only interactive and text-bearing elements, one line each,
  with a short stable ref: `e12 button "General"`, `e13 textfield "Search" value=""`. Act by ref
  (`tap ref=e12`). The raw AXe JSON stays available as `ui_tree(raw: true)`. This is the Playwright
  "snapshot" idea and is the single biggest token saving.
- **Wait for settled, not for seconds.** After an action, wait until the tree stops changing (two
  equal snapshots ~300 ms apart) with a timeout. No agent should ever call sleep.
- **Few tools, grouped.** Tool definitions cost context in every turn. Group system settings into one
  `set` tool with an enum rather than fifteen tools. Target ~25 tools.
- **Errors say what to do next.** "App not running: it crashed at 19:42:03, see `crash_report`" beats
  "tap failed".
- **Everything addresses a device by name or UDID,** so parallel agents can share one server.

## The surface, by priority

Feasibility: **simctl** = a built-in subcommand; **files** = editing the device's data directory;
**AXe** = through AXe; **research** = needs a spike before promising it.

### Tier 1: the loop (build first)

**Status (2026-12-16):** `screen` and act-by-ref are built. `tap`, `type`, `swipe`, `button`, `launch` and `open_url` return the settled screen.
Measured on iOS 27.2: `describe-ui` returns 240–310 KB for about 130 nodes, in 0.2 s warm and 1.9 s cold. The compact screen is 0.6–2 KB.
A live action takes about 2–2.5 s with its settle wait. AXe 2.3 also has `describe-ui --agent`, a 2 KB snapshot whose refs expire after 59 s. It lists controls hidden under sheets and repeats text, so leansim keeps its own screen. `logs` (stdout and stderr captured at launch, plus the app's own os_log), `crash_report` (newest `.ips` for the device, matched by `coalitionName`) and `alert` (structured; read, wait, answer by label or ref) are built as well. A crash of the app in front shows up in the next action's reply. Tier 1 is complete. Of Tier 2, `set` (without `orientation`, `hardware_keyboard` or location routes), `permission`, `app_data` and `reset_app` are built. `screen` also reads views that another process draws (permission sheets such as Health, widget settings, the photo picker, the share sheet, web pages), which `describe-ui` omits: hit tests at single points do find them. `tap` takes `hold` instead of a separate `press`. Notifications are not in `simctl privacy`; their grant lives in BulletinBoard's keyed archives, so for now agents answer the prompt with `alert`. `reset_app` resets the whole device's keychain, since simctl has no per-app reset.

| Tool | What it does | How |
|---|---|---|
| `screen` | Compact tree with refs + app state + alerts; `screenshot: true` adds a downscaled PNG | AXe + ps |
| `tap` / `type` / `swipe` / `scroll_to` | Act by ref, label or point; return the settled `screen` | AXe |
| `wait_for` | Element appears / disappears, or screen settles | AXe |
| `alert` | Read and answer whatever system alert is up (permission, "Open in…", rating) | AXe (SpringBoard tree) |
| `run_app` | Build a scheme (xcodebuild, cached DerivedData), install, launch with args/env, return `screen` | xcodebuild + simctl |
| `launch` / `terminate` / `open_url` | As now, but returning `screen` | simctl |
| `logs` | App's os_log + stdout since launch, filtered, tail N | simctl spawn log / launch --console-pty |
| `crash_report` | Latest crash for the app, symbolicated summary | files (DiagnosticReports) |
| `checkpoint` / `restore` | Save the device's state under a name; restore it in seconds | APFS clone of the same device’s data directory, 17.6–20.4 s including reboot |

After onboarding, call `checkpoint` with `device` and `name: "imported"` (optional `replace: true`).
Use `action: "list"` for the device or `action: "delete"` with a name. Save preserves the boot state.
Call `restore` with that device and name to discard subsequent changes, then `launch` the app.
Pool release removes all checkpoints for the slot.

### Tier 2: direct setup (replace acted-out taps)

| Tool | Covers | How |
|---|---|---|
| `set` | `appearance` light/dark · `content_size` (Dynamic Type) · `increase_contrast` · `locale` (language + region, reboot) · `status_bar` (9:41, full bars) · `location` (point or route) · `orientation` · `hardware_keyboard` · `reduce_motion` | simctl ui / status_bar / location; files/defaults for locale and motion; orientation **research** |
| `permission` | grant / revoke / reset camera, photos, location, contacts, notifications… per app | simctl privacy |
| `push` | Send a notification payload (also Live Activity updates) | simctl push |
| `add_media` | Photos, videos, contacts | simctl addmedia |
| `add_file` | Put a file in the Files app, or hand it to an app as "Open in…" | files + openurl — **research** |
| `pasteboard` | read / write | simctl pbcopy / pbpaste |
| `app_data` | Container path; list/read/write files; read/write UserDefaults; read-only SQL on a store | simctl get_app_container + files |
| `reset_app` | Uninstall-free reset: clear container, defaults, keychain items | files + simctl keychain |
| `biometrics` | Enroll Face ID; next match succeeds / fails | notifyutil to BiometricKit_Sim — **research** |
| `memory_warning` / `background` / `foreground` | Lifecycle events | **research** (memory warning); home button + launch for the rest |
| `record` | Start/stop screen recording to MP4 | simctl io recordVideo |

### Tier 3: system surfaces

| Tool | Covers | How |
|---|---|---|
| `home_screen` | Add / remove widgets (any size, page, position, into a stack), app icons, wallpaper (plain, to save memory) | files: IconState.plist (docs/widgets-research.md) |
| `widget_reload` | Force timeline reload for an app's widgets | **research** (chronod) |
| `lock_screen` | Lock, show the Lock Screen, add Lock Screen widgets | AXe + **research** |
| `controls` | Control Center controls | **research** |
| `notifications` | List delivered notifications, tap one | AXe on Notification Center |
| `storekit` | List / clear / refund transactions, set storefront, interrupted purchase | **research**: Xcode drives StoreKit testing privately; may need the app's StoreKit config + a debug hook |
| `app_intent` | Run an App Intent / Shortcut by name | **research** (shortcuts CLI in the sim?) |

### Tier 4: fleet (the lean-specific part)

| Tool | Covers |
|---|---|
| `acquire` / `release` | Get a lean clone of a golden image (runtime × model × profile), give it back |
| `matrix` | Run one scripted flow on several devices at once (sizes × languages × appearance), return screenshots per cell |
| `memory` | Footprint of a device or of the app process alone |
| `profile` | Apply / reset / status of a lean profile |

## Leave to other tools
- Project editing, SwiftPM, code signing: the agent's own tools.
- Full XCTest orchestration: `run_app` builds and launches; running a test plan stays `xcodebuild test`
  (a thin `run_tests` that returns failures as structured data is a cheap later add).

## An acceptance test
An agent with only leansim tools should be able to take a typical app through:
1. `run_app` in pt-BR, dark mode, accessibility-large Dynamic Type.
2. `add_file` a document and get it into the app the way another app's "Open in" does.
3. Walk onboarding, open a screen, `checkpoint` as `imported`.
4. `storekit`: buy an in-app purchase with the local configuration, then `restore` to `imported` and refund.
5. `home_screen` one of the app's widgets, read it back with `screen`.
6. Take an App Store screenshot set with `status_bar` at 9:41, replacing a manual screenshot script.

## Evidence: how agents have actually used the simulator here

Tallied from the author's Claude Code transcripts across three iOS app projects (~440
simulator/Xcode shell calls, 2026-09 to 2026-12). Codex sessions are not included.

| Kind | Calls |
|---|---|
| xcodebuild (146 build, 103 test — 79 of those `-only-testing`, mostly the render tests) | 249 |
| screenshots | 109 |
| boot / shutdown / create / erase | 86 |
| launch / terminate / install | 68 |
| openurl (mostly Safari on a local page, to check web output) | 32 |
| app container / data | 28 |
| locale / appearance / defaults | 15 |
| status bar | 4 |
| logs / crash reports | ~5 |
| **tapping or reading the screen (AXe, idb, osascript)** | **0** |

The agents never drove the UI. They reached screens through **debug launch arguments**
(the three most used screenshot arguments were passed 21, 16 and 13 times) and looked
with screenshots, and spent most of their calls on build → test → launch → screenshot. Part of that is
because no tapping tool existed, so this shows today's loop, not the ceiling. Still, it says the first
win is making *that loop* cheap and parallel, and that tapping matters most for what launch arguments
cannot reach: system sheets and alerts, "Open in…", purchases, the Home Screen.

## Checked so far
- simctl has built-in subcommands for: appearance, content size, increase contrast, status bar, location,
  privacy, push, addmedia, pasteboard, app container, keychain, recordVideo, openurl, clone (verified in `simctl help`).
- AXe reads a typical 240–310 KB tree in about 0.2 s. Settings rows expose nested controls that
  `screen` combines into one ref, using the switch frame for checkbox taps.
- Same-UDID restore took 17.6–20.4 s with a cold boot and 1.27 s while shut down.
  See [the live measurements](baseline.md#checkpoints-2026-12-16).
- Widgets in IconState.plist: read from the files only, not tried live.
- Not checked at all: "Open in…" from outside, StoreKit control, Face ID, orientation, widget reload.

## Suggested order (revised with the evidence)
1. **The loop, cheap and parallel:** `run_app` (build once, install, launch with arguments) and
   `capture` (launch with arguments → wait → screenshot, across several lean devices at once:
   sizes × languages × appearance). This is what agents already do 200+ times; leansim's memory
   savings are what let it run on three devices instead of one.
2. **Measure AXe** (`describe-ui` size and latency on a busy screen). Then the compact `screen` with refs,
   and actions that return it.
3. `logs`, `crash_report`, `alert`.
4. `set`, `permission`, `app_data`, `reset_app` — thin simctl wrappers, fast to build.
5. `checkpoint`/`restore` (done, measured above).
6. Research spikes, each before promising the tool: `add_file` ("Open in…"), `storekit`, `home_screen` widgets.
7. The rest of Tier 3 as needs show up.
