import LeanSimCore
import MCP

struct ToolSpec: Sendable {
    let tool: Tool
    let fields: [String: Value]
    let required: [String]

    init(_ name: String, _ description: String, _ properties: [String: Value] = [:],
         required: [String] = []) {
        var fields = properties
        if ["tap", "type", "button", "swipe"].contains(name) {
            fields["expect_text"] = ["type": "string", "description": "Wait for visible text after input."]
            fields["expect_id"] = ["type": "string", "description": "Wait for a visible accessibility ID after input."]
        }
        let deviceless = ["list_devices", "run_app", "capture", "profile", "acquire", "pool"]
        if !["run_app", "capture", "acquire", "pool"].contains(name) { fields["device"] = [
            "type": "string", "minLength": 1,
            "description": name == "create_lean_device" ? "New simulator name" : "Exact simulator name or UDID",
        ] }
        if Self.leased.contains(name) || name == "release" {
            fields["lease"] = ["type": "string", "minLength": 1,
                               "description": "The lease acquire returned. Required for a pool device that is acquired."]
        }
        let required = (deviceless.contains(name) ? [] : ["device"]) + required
        self.fields = fields
        self.required = required
        tool = Tool(name: name, description: description, inputSchema: [
            "type": "object", "properties": .object(fields),
            "required": .array(required.map(Value.string)), "additionalProperties": false,
        ])
    }

    /// Destructive tools: on an acquired pool device they need its lease.
    static let leased: Set<String> = ["erase", "delete", "restore", "profile", "reset_app", "uninstall", "checkpoint"]

    func validate(_ args: [String: Value]) throws {
        if tool.name == "checkpoint", args["action"] != "list", args["name"] == nil {
            throw LeanSimError.invalid("Missing name.")
        }
        for key in required where args[key] == nil { throw LeanSimError.invalid("Missing \(key).") }
        for (key, value) in args {
            guard let schema = fields[key]?.objectValue else { throw LeanSimError.invalid("Unexpected argument: \(key)") }
            let valid: Bool
            switch schema["type"] {
            case "string": valid = value.stringValue?.isEmpty == false
            case "integer": valid = value.intValue != nil
            case "number": valid = value.doubleValue != nil || value.intValue != nil
            case "array":
                let objects = schema["items"]?.objectValue?["type"] == "object"
                valid = value.arrayValue?.allSatisfy { objects ? $0.objectValue != nil : $0.stringValue != nil } == true
            case "boolean": valid = value.boolValue != nil
            case "object" where schema["properties"] != nil: valid = value.objectValue != nil
            case "object": valid = value.objectValue?.values.allSatisfy { $0.stringValue != nil } == true
            default: valid = false
            }
            guard valid, schema["enum"]?.arrayValue?.contains(value) != false else {
                throw LeanSimError.invalid("Invalid value for \(key). Expected \(schema).")
            }
        }
    }

    static let all: [ToolSpec] = {
        let string: Value = ["type": "string", "minLength": 1]
        let number: Value = ["type": "number"]
        let tier: Value = ["type": "string", "enum": ["safe", "aggressive"]]
        let enable: Value = ["type": "array", "items": string,
                             "description": "Feature categories or single services (com.apple.healthd or healthd) to keep enabled. Use profile action categories to list them."]
        let bundle = ["bundle": string]
        return [
            ToolSpec("list_devices", "List simulators, optionally filtering by device."),
            ToolSpec("create_lean_device", "Create a simulator and return its UDID, shut down. Supply stock (default) or a profile JSON path. Aggressive includes safe (default).", [
                "model": string, "runtime": string, "profile": string,
                "tier": tier, "enable": enable,
            ], required: ["model", "runtime"]),
            ToolSpec("profile", "List categories with action categories and a profile JSON path (no device needed). On a booted device, apply a profile path with optional tier (default safe) and enable array, inspect status, or reset managed overrides. Reboot to reload previously removed jobs.", [
                "action": ["type": "string", "enum": ["categories", "apply", "status", "reset"]],
                "profile": string, "tier": tier, "enable": enable,
            ], required: ["action"]),
            ToolSpec("acquire", "Get a lean simulator of your own, booted from a ready slot or newly provisioned. Needs a template for the model, runtime and enabled categories (leansim template create). Returns the device's UDID and a lease; release it with that lease when done.", [
                "model": ["type": "string", "minLength": 1, "description": "Device type name, e.g. iPhone 18 Pro"],
                "runtime": string, "enable": enable,
                "locale": ["type": "string", "pattern": "^[a-z]{2,3}([-_][A-Za-z0-9]{2,8})*$", "description": "Language and region for this session, e.g. en-US. Default: the template's"],
                "early_access": ["type": "boolean", "description": "Return after the Home Screen is readable. Keep this MCP server running until pool reports cleanup verified. Default false."],
                "owner": ["type": "string", "minLength": 1, "description": "Who holds the device, shown in pool"],
            ], required: ["model", "runtime", "owner"]),
            ToolSpec("release", "Give back a device from acquire, with the lease acquire returned: it is shut down (returns in seconds), then reset from its template in the background, discarding apps and data. delete removes the slot instead.", [
                "delete": ["type": "boolean"],
            ], required: ["lease"]),
            ToolSpec("pool", "List templates and pool slots with owner and state; measure adds footprint and process count for booted slots. Also reports free host memory.", [
                "measure": ["type": "boolean"],
            ]),
            ToolSpec("checkpoint", "Save the device's state (apps, data, settings) under a name to return to with restore, e.g. after onboarding. A running device shuts down for the copy and boots again (~20 s). list shows its checkpoints; delete removes one. Releasing a pool device deletes its checkpoints.", [
                "action": ["type": "string", "enum": ["save", "list", "delete"], "description": "Default save"],
                "name": ["type": "string", "pattern": "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"],
                "replace": ["type": "boolean", "description": "Overwrite a checkpoint of the same name"],
            ]),
            ToolSpec("restore", "Put the device back to a checkpoint: shut down, swap in the saved data (~1 s), boot. Apps are not running afterwards; launch yours again.", [
                "name": ["type": "string", "pattern": "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"],
            ], required: ["name"]),
            ToolSpec("clone", "Clone a shut down simulator under a new name.", ["name": string], required: ["name"]),
            ToolSpec("boot", "Boot headlessly and wait for the system to finish starting."),
            ToolSpec("shutdown", "Shut down a simulator."),
            ToolSpec("erase", "Erase all content and settings on a shut down simulator."),
            ToolSpec("delete", "Permanently delete a simulator."),
            ToolSpec("memory", "Memory footprint of a booted simulator: total and the 25 largest processes (phys_footprint, compressed and swapped pages included)."),
            ToolSpec("install_app", "Install an app from a local .app path.", ["path": string], required: ["path"]),
            ToolSpec("launch", "Launch an app by bundle identifier and return its settled first screen.", [
                "bundle": string, "args": ["type": "array", "items": ["type": "string"]],
                "env": ["type": "object", "additionalProperties": ["type": "string"]],
            ], required: ["bundle"]),
            ToolSpec("terminate", "Terminate an app.", bundle, required: ["bundle"]),
            ToolSpec("uninstall", "Uninstall an app.", bundle, required: ["bundle"]),
            ToolSpec("open_url", "Open a URL on the simulator and return the settled screen.", ["url": string], required: ["url"]),
            ToolSpec("logs", "An app's output since leansim last launched it: stdout, stderr (print and NSLog land here), and os_log messages from the app's own code plus faults. lines caps each stream (default 100); all keeps every os_log message of the process; since (seconds) overrides the window.", [
                "bundle": string, "since": ["type": "integer", "minimum": 1, "maximum": 3600],
                "lines": ["type": "integer", "minimum": 1, "maximum": 2000], "all": ["type": "boolean"],
            ], required: ["bundle"]),
            ToolSpec("crash_report", "The newest crash on this device, optionally for one bundle: exception, message (fatal error, assertion, exception reason) and the crashed thread's frames with the app's own marked ›, plus the .ips path.", [
                "bundle": string,
            ]),
            ToolSpec("alert", "Read the system or app alert on screen (title, message, buttons), waiting up to wait seconds for one; with button (a ref or label, e.g. Allow), answer it and return the settled screen.", [
                "button": string, "wait": ["type": "number", "minimum": 0, "maximum": 30],
            ]),
            ToolSpec("set", "Change device settings directly instead of tapping through Settings; give any combination. locale (e.g. en-US, pt-BR) reboots the device when it changes; reduce_motion reaches apps when relaunched. Returns what changed.", [
                "appearance": ["type": "string", "enum": ["light", "dark"]],
                "content_size": ["type": "string", "enum": .array(Simulator.contentSizes.map { .string($0) })],
                "increase_contrast": ["type": "boolean"], "reduce_motion": ["type": "boolean"],
                "locale": ["type": "string", "pattern": "^[a-z]{2,3}([-_][A-Za-z0-9]{2,8})*$"],
                "status_bar": ["type": "string", "enum": ["clean", "clear"], "description": "clean: 9:41, full bars, charged"],
                "location": ["type": "string", "description": "latitude,longitude, or clear"],
            ]),
            ToolSpec("permission", "Grant, revoke or reset a privacy permission for an app without its prompt. The app may be terminated. Notifications cannot be preset: answer the prompt with alert.", [
                "action": ["type": "string", "enum": ["grant", "revoke", "reset"]],
                "service": ["type": "string", "enum": .array((Simulator.privacyServices + ["notifications"]).map { .string($0) })],
                "bundle": string,
            ], required: ["action", "service"]),
            ToolSpec("app_data", "Inspect or change an app's sandbox. path: the container path. list: files with sizes under path. read: a file (plists as XML, SQLite as its table list). write: content to a file. defaults: read the app's UserDefaults, or one key, or write key=value with type. sql: a read-only SQLite query on the file at path, as JSON. Paths are relative to the container and stay inside it; container is data (default), app or an app group id.", [
                "bundle": string,
                "action": ["type": "string", "enum": ["path", "list", "read", "write", "defaults", "sql"]],
                "path": string, "container": string, "content": string, "key": string, "value": string,
                "type": ["type": "string", "enum": ["string", "bool", "int", "float"]], "query": string,
            ], required: ["bundle", "action"]),
            ToolSpec("reset_app", "Return an installed app to a fresh install's state without reinstalling: terminate it, empty its data container and preferences, reset its permissions. groups also empties its app group containers; keychain resets the keychain of the whole device.", [
                "bundle": string, "groups": ["type": "boolean"], "keychain": ["type": "boolean"],
            ], required: ["bundle"]),
            ToolSpec("screenshot", "Return a PNG at a fraction of native size (default 0.5), optionally saving the same PNG.", [
                "path": string, "scale": ["type": "number", "exclusiveMinimum": 0, "maximum": 1],
            ]),
            ToolSpec("ui_tree", "Return the current accessibility tree as JSON."),
            ToolSpec("wait_for", "Wait for text (case-insensitive substring) or an exact accessibility id. Timeout in seconds (default 10).", [
                "text": string, "id": string, "timeout": number,
            ]),
            ToolSpec("screen", "The settled screen: one line per element, interactive ones with a ref (e1, e2…) to pass to tap or type. About 1 KB, against 250 KB for ui_tree. Includes views from other processes (Health and share sheets, widget settings, web pages), which ui_tree omits; small items in those can be missing. screenshot adds a PNG at 0.5 scale.", [
                "screenshot": ["type": "boolean"],
            ]),
            ToolSpec("tap", "Tap a ref from the last screen (preferred), or x and y in points, an accessibility id, or a label: matched on the screen as listed (exact, then ignoring case and accents, then the only element containing it). hold makes it a long press, e.g. 1 second to open a context menu or edit the Home Screen. Returns the settled screen.", [
                "ref": ["type": "string", "pattern": "^e[0-9]+$"], "x": number, "y": number, "id": string, "label": string,
                "hold": ["type": "number", "exclusiveMinimum": 0, "maximum": 10],
            ]),
            ToolSpec("swipe", "Swipe between points. Duration in seconds (default 1). Returns the settled screen.", [
                "start_x": number, "start_y": number, "end_x": number, "end_y": number, "duration": number,
            ], required: ["start_x", "start_y", "end_x", "end_y"]),
            ToolSpec("type", "Type into the focused field, or into a field's ref after tapping it. Returns the settled screen.", [
                "text": string, "ref": ["type": "string", "pattern": "^e[0-9]+$"],
            ], required: ["text"]),
            ToolSpec("run_app", "Build an Xcode scheme once for the simulator (incremental, cached DerivedData), then install and launch it on each device in parallel, booting them if needed. Builds of the same project and scheme queue, and at most two builds run at once on the Mac. Returns the app path, bundle id, build time and each device's pid or error. Build errors come back as the compiler's error lines.", [
                "devices": ["type": "array", "items": ["type": "string"], "minItems": 1, "description": "Simulator names or UDIDs"],
                "project": ["type": "string", "minLength": 1, "description": "Absolute path to a .xcodeproj or .xcworkspace"],
                "scheme": string, "configuration": string,
                "args": ["type": "array", "items": ["type": "string"], "description": "Launch arguments, e.g. debug flags that open a screen"],
                "launch": ["type": "boolean", "description": "Default true. false stops after installing: use it when capture comes next, which launches the app itself"],
                "jobs": ["type": "integer", "minimum": 1, "description": "Limit xcodebuild's parallel jobs, e.g. 4 when other agents are working (default: Xcode decides)"],
                "env": ["type": "object", "additionalProperties": ["type": "string"]],
            ], required: ["devices", "project", "scheme"]),
            ToolSpec("capture", "Relaunch an installed app with arguments on one or more devices and screenshot it, devices in parallel. Each variant sets a device's appearance, Dynamic Type size and app language (as launch arguments, no reboot). Use for reviewing a screen across sizes, languages and light/dark in one call. A setting a variant omits stays as the device had it. Returns each screenshot as an image plus its saved path; for many variants pass previews false and open the paths you need.", [
                "bundle": string,
                "variants": ["type": "array", "minItems": 1, "items": ["type": "object", "properties": [
                    "device": string, "appearance": ["type": "string", "enum": ["light", "dark"]],
                    "content_size": ["type": "string", "enum": .array(Simulator.contentSizes.map { .string($0) })],
                    "locale": ["type": "string", "description": "BCP-47, e.g. pt-BR"],
                ], "required": ["device"]]],
                "args": ["type": "array", "items": ["type": "string"]],
                "env": ["type": "object", "additionalProperties": ["type": "string"]],
                "wait_for_text": ["type": "string", "minLength": 1, "description": "Capture once this text is on screen"],
                "settle": ["type": "number", "description": "Seconds to wait before capturing, after wait_for_text if given. Default: 2, or with wait_for_text until the screen stops changing (about 2 s at most)"],
                "clean_status_bar": ["type": "boolean", "description": "9:41, full bars, charged"],
                "out_dir": string,
                "previews": ["type": "boolean", "description": "Default true. false returns saved paths without images"],
                "scale": ["type": "number", "exclusiveMinimum": 0, "maximum": 1, "description": "Fraction of native size for the returned images (default 0.4); saved files are full size"],
            ], required: ["bundle", "variants"]),
            ToolSpec("button", "Press a hardware button and return the settled screen.", [
                "button": ["type": "string", "enum": .array(HardwareButton.allCases.map { .string($0.rawValue) })],
            ], required: ["button"]),
        ]
    }()
}
