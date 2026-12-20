# Home Screen widgets: what the files say (iOS 27.2, static reading)

Read from an existing simulator's data directory without booting it. The live
spike (Phase 3) has to confirm each point; nothing here is tested yet.

## Where the layout lives
`<device>/data/Library/SpringBoard/`
- `IconState.plist` — the current layout. Keys: `buttonBar` (dock), `iconLists` (pages),
  `listUniqueIdentifiers` (one UUID per page), `today`, `ignored`, plus folder fields.
- `DesiredIconState.plist` — a different, default-looking layout (Weather stack, Phone/Safari/
  Messages/Music dock). Probably the template SpringBoard falls back to, or what a
  "Reset Home Screen Layout" would restore. Not JSON-convertible (has a non-JSON type); read it with plutil -p.
- `RecentAppLayouts.pb.lzfse` — app switcher; irrelevant.

## A page
A page is an array, read in order. Each item is either a bundle id string (an app icon) or a dict:
a widget, a stack of widgets, or a folder (`listType: folder` with its own `iconLists`). SpringBoard
flows the items into the grid; there are no coordinates, so **position = index in the page array**.

## A widget
```
elementType       = "widget"
widgetIdentifier  = the WidgetKit kind (e.g. "com.apple.CalendarWidget.CalendarUpNextWidget";
                    for Maps it is just "com.apple.Maps"; for News, "today")
bundleIdentifier  = the widget extension's bundle id (com.apple.mobilecal.CalendarWidgetExtension)
containerBundleIdentifier = the app (com.apple.mobilecal)
gridSize          = small | medium | large (and presumably extraLarge on iPad)
uniqueIdentifier  = a fresh UUID
displayIdentifier = a UUID (on top-level widgets and stacks)
iconType          = "custom"
allowsSuggestions / allowsExternalSuggestions = true
```
A **stack** is a dict with the same outer keys (`gridSize`, `displayIdentifier`, `iconType`, …) and an
`elements` array of widget dicts, which then carry only elementType, widgetIdentifier, bundle ids and uniqueIdentifier.

## Configuration
Nothing in IconState holds an intent configuration. chronod keeps widget state in
`<device>/data/Library/chronod/chrono.sql` (tables `ExtensionMetadata`, `Descriptors` — a blob per
extension, `WidgetMetadata` — kind per extension, `HostConfigs`, `ReloadState`, …). `HostConfigs` is
the likely home of a placed widget's configuration. A static widget should need only the IconState
entry; a configurable one with non-default intent values probably needs a HostConfigs row too.

## Recipe to try (Phase 3 spike)
1. Read the extension bundle id and kinds: from the app's `PlugIns/*.appex/Info.plist`
   (`NSExtension.NSExtensionPointIdentifier = com.apple.widgetkit-extension`), and the kinds from
   chrono.sql's `WidgetMetadata` once chronod has seen the app (after install and one boot).
2. Shut SpringBoard out of the way. Simplest: shut the device down, then edit the plist offline. Faster:
   `launchctl bootout` SpringBoard, edit, `kickstart`. Editing while it runs gets overwritten.
3. Insert the widget dict at the requested index of the requested page (create the page, and its
   `listUniqueIdentifiers` UUID, if needed). Remove an app icon or widget from the page if the grid would overflow.
4. Boot, or kickstart SpringBoard. Verify with the UI tree, then a screenshot.
5. Check that SpringBoard does not rewrite the entry away (wait, reboot, read the plist again).
