import ArgumentParser
import Foundation
import LeanSimCore
import LeanSimMCP

@main
struct LeanSim: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "leansim", abstract: "Operate iOS simulators headlessly.", version: "0.1.0",
        subcommands: [
            List.self, Create.self, Clone.self, Boot.self, Shutdown.self, Erase.self, Delete.self,
            Install.self, Launch.self, Terminate.self, Uninstall.self, OpenURL.self, Logs.self, CrashReportCommand.self, AlertCommand.self,
            SetCommand.self, PermissionCommand.self, AppDataCommand.self, ResetApp.self,
            Screenshot.self, ScreenCommand.self, UITree.self, WaitFor.self, Tap.self, Swipe.self, TypeText.self,
            Button.self, Memory.self, RunApp.self, Capture.self, HomeScreen.self, ProfileCommand.self, TemplateCommand.self, PoolCommand.self, CheckpointCommand.self, RestoreCommand.self, Smoke.self, Trim.self, MCP.self, Adopt.self,
        ])
}

struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp", abstract: "Serve MCP over stdio.",
        discussion: """
        By default the server acts only on simulators leansim created (leansim create and clone, \
        templates and pool slots, and devices made through MCP) or that you adopted. Your other \
        simulators cannot be erased, deleted or changed by an agent.
        """)
    @Flag(help: "Let agents act on every simulator on this Mac, including your own.") var allowAnyDevice = false
    func run() async throws { try await LeanSimServer.run(allowAnyDevice: allowAnyDevice) }
}

struct Adopt: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Let the MCP server act on an existing simulator, as if leansim had created it.")
    @OptionGroup var target: Target
    func run() throws {
        let sim = try Xcode().simulator(target.device)
        try PoolStore().markManaged(sim.udid)
        try target.output.printResult(["action": "adopt", "udid": sim.udid], human: "adopted \(sim.udid)")
    }
}

struct OutputOptions: ParsableArguments {
    @Flag(help: "Emit JSON.") var json = false

    func printResult<T: Encodable>(_ value: T, human: @autoclosure () -> String) throws {
        if json {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            print(String(decoding: try encoder.encode(value), as: UTF8.self))
        } else {
            print(human())
        }
    }
}

struct Target: ParsableArguments {
    @Argument(help: "Exact simulator name or UDID.") var device: String
    @OptionGroup var output: OutputOptions
}

protocol DeviceCommand: ParsableCommand {
    var target: Target { get }
    func perform(_ sim: Simulator) throws
}

extension DeviceCommand {
    func run() throws {
        let sim = try Xcode().simulator(target.device)
        try perform(sim)
        let action = Self.configuration.commandName ?? String(describing: Self.self).lowercased()
        try target.output.printResult(["action": action, "udid": sim.udid], human: "\(action) succeeded on \(sim.udid)")
    }
}

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List simulators.")
    @Argument var device: String?
    @OptionGroup var output: OutputOptions
    func run() throws {
        let devices = try Xcode().listDevices(device: device)
        try output.printResult(devices, human: devices.map {
            "\($0.name)  \($0.udid)  \($0.state)  \($0.runtime)\($0.isAvailable ? "" : " (unavailable)")"
        }.joined(separator: "\n"))
    }
}

struct Create: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Create a stock simulator.")
    @Argument var name: String
    @Option var model: String
    @Option var runtime: String
    @OptionGroup var output: OutputOptions
    func run() throws {
        let id = try Xcode().create(name: name, model: model, runtime: runtime)
        try PoolStore().markManaged(id)
        try output.printResult(["name": name, "udid": id], human: id)
    }
}

struct Clone: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Clone a shut down simulator.")
    @OptionGroup var target: Target
    @Argument var name: String
    func run() throws {
        let id = try Xcode().simulator(target.device).clone(name: name)
        try PoolStore().markManaged(id)
        try target.output.printResult(["name": name, "udid": id], human: id)
    }
}

struct Boot: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Boot and wait for startup.")
    @OptionGroup var target: Target
    func perform(_ sim: Simulator) throws { try sim.boot() }
}

struct Shutdown: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Shut down one simulator.")
    @OptionGroup var target: Target
    func perform(_ sim: Simulator) throws { try sim.shutdown() }
}

struct Erase: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Erase content and settings.")
    @OptionGroup var target: Target
    func perform(_ sim: Simulator) throws { try sim.erase() }
}

struct Delete: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Permanently delete one simulator.")
    @OptionGroup var target: Target
    func perform(_ sim: Simulator) throws { try sim.delete() }
}

struct Install: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Install an app from a .app path.")
    @OptionGroup var target: Target
    @Argument var path: String
    func perform(_ sim: Simulator) throws { try sim.install(path: path) }
}

struct Launch: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Launch an app. Pass app arguments after --.")
    @OptionGroup var target: Target
    @Argument var bundle: String
    @Option(help: "KEY=VALUE, repeatable.") var env: [String] = []
    @Argument(parsing: .postTerminator) var args: [String] = []
    func run() throws {
        var values: [String: String] = [:]
        for item in env {
            guard let i = item.firstIndex(of: "=") else { throw ValidationError("Expected --env KEY=VALUE") }
            values[String(item[..<i])] = String(item[item.index(after: i)...])
        }
        let result = try Xcode().simulator(target.device).launch(bundle: bundle, args: args, env: values)
        try target.output.printResult(["launch": result], human: result)
    }
}

struct Terminate: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Terminate an app.")
    @OptionGroup var target: Target
    @Argument var bundle: String
    func perform(_ sim: Simulator) throws { try sim.terminate(bundle: bundle) }
}

struct Uninstall: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Uninstall an app.")
    @OptionGroup var target: Target
    @Argument var bundle: String
    func perform(_ sim: Simulator) throws { try sim.uninstall(bundle: bundle) }
}

struct OpenURL: DeviceCommand {
    static let configuration = CommandConfiguration(commandName: "open-url", abstract: "Open a URL.")
    @OptionGroup var target: Target
    @Argument var url: String
    func perform(_ sim: Simulator) throws { try sim.openURL(url) }
}

struct Logs: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show an app's stdout, stderr and own os_log messages since leansim last launched it.")
    @OptionGroup var target: Target
    @Argument var bundle: String
    @Option(help: "Seconds of history instead of since launch, 1–3600.") var since: Int?
    @Option(help: "Last lines of each stream.") var lines = 100
    @Flag(help: "Every os_log message of the process, not just the app's own.") var all = false
    func run() throws {
        let logs = try Xcode().simulator(target.device).appLogs(bundle: bundle, lines: lines, all: all, since: since)
        try target.output.printResult(logs, human: logs.summary)
    }
}

struct CrashReportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "crash-report", abstract: "Summarize the newest crash on a device.")
    @OptionGroup var target: Target
    @Option(help: "Only this app.") var bundle: String?
    func run() throws {
        guard let report = try Xcode().simulator(target.device).latestCrash(bundle: bundle) else {
            print("No crash report\(bundle.map { " for \($0)" } ?? "") from this device in the last 7 days.")
            throw ExitCode.failure
        }
        try target.output.printResult(report, human: report.summary)
    }
}

struct AlertCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "alert", abstract: "Read the alert on screen, or answer it.")
    @OptionGroup var target: Target
    @Option(help: "A button's ref or label.") var button: String?
    @Option(help: "Seconds to wait for an alert.") var wait = 0.0
    func run() throws {
        let sim = try Xcode().simulator(target.device)
        let agent = try AgentLoop(simulator: sim, driver: AXe(simulator: sim))
        let result = try agent.alert(button: button, wait: wait)
        if result.alert == nil { print("No alert on screen."); throw ExitCode.failure }
        try target.output.printResult(result.screen, human: result.screen.compact)
    }
}

struct SetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set", abstract: "Change device settings directly.",
        discussion: "A locale change reboots the device. Reduce motion reaches apps when they are relaunched.")
    @OptionGroup var target: Target
    @Option(help: "light or dark.") var appearance: String?
    @Option(name: .customLong("content-size"), help: "Dynamic Type size, e.g. large or accessibility-large.") var contentSize: String?
    @Option(name: .customLong("increase-contrast"), help: "on or off.") var increaseContrast: Switch?
    @Option(name: .customLong("reduce-motion"), help: "on or off.") var reduceMotion: Switch?
    @Option(help: "Language and region, e.g. en-US.") var locale: String?
    @Option(name: .customLong("status-bar"), help: "clean or clear.") var statusBar: String?
    @Option(help: "latitude,longitude or clear.") var location: String?
    func run() throws {
        var settings = DeviceSettings()
        settings.appearance = appearance
        settings.contentSize = contentSize
        settings.increaseContrast = increaseContrast.map { $0 == .on }
        settings.reduceMotion = reduceMotion.map { $0 == .on }
        settings.locale = locale
        settings.statusBar = statusBar
        settings.location = location
        let done = try Xcode().simulator(target.device).apply(settings)
        try target.output.printResult(done, human: done.joined(separator: "\n"))
    }
}

enum Switch: String, ExpressibleByArgument { case on, off }
extension PermissionAction: ExpressibleByArgument {}
extension AppDataAction: ExpressibleByArgument {}

struct PermissionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "permission", abstract: "Grant, revoke or reset a privacy permission.",
        discussion: "Services: \(Simulator.privacyServices.joined(separator: ", ")).")
    @OptionGroup var target: Target
    @Argument var action: PermissionAction
    @Argument var service: String
    @Argument var bundle: String?
    func run() throws {
        let done = try Xcode().simulator(target.device).permission(action, service: service, bundle: bundle)
        try target.output.printResult(["result": done], human: done)
    }
}

struct AppDataCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "app-data", abstract: "Inspect or change an app's sandbox.",
        discussion: "Actions: path, list, read, write, defaults, sql. Paths are relative to the container.")
    @OptionGroup var target: Target
    @Argument var bundle: String
    @Argument var action: AppDataAction
    @Argument(help: "A path inside the container.") var path: String?
    @Option(help: "data, app or an app group id.") var container = "data"
    @Option(help: "Content to write.") var content: String?
    @Option(help: "Defaults key.") var key: String?
    @Option(help: "Defaults value to write.") var value: String?
    @Option(help: "Defaults value type: string, bool, int or float.") var type: String?
    @Option(help: "Read-only SQL query.") var query: String?
    func run() throws {
        let result = try Xcode().simulator(target.device).appData(
            bundle: bundle, action: action, path: path, container: container, content: content,
            key: key, value: value, type: type, query: query)
        try target.output.printResult(["result": result], human: result)
    }
}

struct ResetApp: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reset-app", abstract: "Return an app to a fresh install's state.")
    @OptionGroup var target: Target
    @Argument var bundle: String
    @Flag(help: "Also empty its app group containers.") var groups = false
    @Flag(help: "Also reset the whole device's keychain.") var keychain = false
    func run() throws {
        let done = try Xcode().simulator(target.device).resetApp(bundle: bundle, groups: groups, keychain: keychain)
        try target.output.printResult(done, human: done.joined(separator: "\n"))
    }
}

struct Screenshot: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Save a PNG screenshot.")
    @OptionGroup var target: Target
    @Argument var path: String
    @Option(help: "Fraction of original size.") var scale = 1.0
    func run() throws {
        try Xcode().simulator(target.device).screenshot(path: path, scale: scale)
        try target.output.printResult(["path": path], human: path)
    }
}

struct UITree: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ui-tree", abstract: "Read the accessibility tree.")
    @OptionGroup var target: Target
    func run() throws {
        let data = try AXe(simulator: Xcode().simulator(target.device)).uiTree()
        let tree = try JSONSerialization.jsonObject(with: data)
        let formatted = try JSONSerialization.data(withJSONObject: tree, options: target.output.json ? [] : [.prettyPrinted])
        print(String(decoding: formatted, as: UTF8.self))
    }
}

struct WaitFor: DeviceCommand {
    static let configuration = CommandConfiguration(commandName: "wait-for", abstract: "Wait for text or an accessibility id.")
    @OptionGroup var target: Target
    @Option var text: String?
    @Option var id: String?
    @Option var timeout = 10.0
    func perform(_ sim: Simulator) throws {
        try AXe(simulator: sim).waitFor(text: text, id: id, timeout: timeout)
    }
}

struct ExpectedScreen: ParsableArguments {
    @Option(help: "Wait for visible text after input.") var expectText: String?
    @Option(help: "Wait for this accessibility ID after input.") var expectId: String?
    func value() throws -> ScreenExpectation? {
        guard expectText != nil || expectId != nil else { return nil }
        return try ScreenExpectation(text: expectText, id: expectId)
    }
}

struct Tap: ParsableCommand {
    @OptionGroup var expected: ExpectedScreen
    static let configuration = CommandConfiguration(
        abstract: "Tap a ref from leansim screen, or by x/y in points, accessibility id or label. Prints the settled screen.")
    @OptionGroup var target: Target
    @Option(help: "A ref such as e3 from the last screen.") var ref: String?
    @Option var x: Double?
    @Option var y: Double?
    @Option var id: String?
    @Option var label: String?
    @Option(help: "Seconds to keep pressing, up to 10: a long press opens context menus and Home Screen editing.") var hold: Double?
    func run() throws {
        let sim = try Xcode().simulator(target.device)
        let loop = try AgentLoop(udid: sim.udid, driver: AXe(simulator: sim))
        let screen: Screen
        if let ref {
            guard x == nil, y == nil, id == nil, label == nil else { throw ValidationError("Use --ref alone.") }
            screen = try loop.tap(ref: ref, hold: hold, expecting: expected.value())
        } else if let label, x == nil, y == nil, id == nil {
            screen = try loop.tap(label: label, hold: hold, expecting: expected.value())
        } else {
            let target = try TapTarget(x: x, y: y, id: id, label: label)
            screen = try loop.perform(hold.map { .press(target, seconds: $0) } ?? .tap(target), expecting: expected.value())
        }
        try target.output.printResult(screen, human: screen.compact)
    }
}

struct Swipe: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Swipe between points.")
    @OptionGroup var target: Target
    @Option var startX: Double
    @Option var startY: Double
    @Option var endX: Double
    @Option var endY: Double
    @Option var duration = 1.0
    func perform(_ sim: Simulator) throws {
        try AXe(simulator: sim).send(.swipe(startX: startX, startY: startY, endX: endX, endY: endY, duration: duration))
    }
}

struct TypeText: ParsableCommand {
    @OptionGroup var expected: ExpectedScreen
    static let configuration = CommandConfiguration(
        commandName: "type", abstract: "Type in the focused field, or tap --ref first. Prints the settled screen.")
    @OptionGroup var target: Target
    @Option(help: "A field's ref from the last screen.") var ref: String?
    @Argument var text: String
    func run() throws {
        let sim = try Xcode().simulator(target.device)
        let screen = try AgentLoop(udid: sim.udid, driver: AXe(simulator: sim)).type(text, ref: ref, expecting: expected.value())
        try target.output.printResult(screen, human: screen.compact)
    }
}

struct Button: DeviceCommand {
    static let configuration = CommandConfiguration(abstract: "Press a hardware button.")
    @OptionGroup var target: Target
    @Argument(help: "home, lock or siri") var button: String
    func perform(_ sim: Simulator) throws {
        guard let kind = HardwareButton(rawValue: button) else { throw ValidationError("Expected home, lock or siri.") }
        try AXe(simulator: sim).send(.button(kind))
    }
}

struct Memory: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Measure a booted simulator's memory footprint.")
    @OptionGroup var target: Target
    func run() throws {
        let sim = try Xcode().simulator(target.device)
        let report = try FootprintMeter().measure(udid: sim.udid)
        try target.output.printResult(report, human: report.summary)
    }
}

struct Smoke: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Boot if needed, set English (US), and run simulator smoke checks.")
    @OptionGroup var target: Target
    func run() throws {
        let report = try Xcode().simulator(target.device).smoke()
        try target.output.printResult(report, human: report.summary)
        if !report.passed { throw ExitCode.failure }
    }
}

struct Trim: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Find a working set of launchd overrides.", subcommands: [Search.self])

    struct Search: ParsableCommand {
        @Option(help: "Shut down, primed simulator.") var base: String
        @Option(help: "JSON string array or plain list of launchd labels.") var candidates: String
        @Option(help: "JSON report and resume checkpoint.") var out: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let result = try TrimSearch.run(base: base, candidates: URL(fileURLWithPath: candidates),
                                            out: URL(fileURLWithPath: out)) { message in
                FileHandle.standardError.write(Data((message + "\n").utf8))
            }
            try output.printResult(result, human: result.summary)
        }
    }
}

struct RunApp: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run-app", abstract: "Build a scheme once, then install and launch it on each device.")
    @Option(help: "A .xcodeproj or .xcworkspace.") var project: String
    @Option var scheme: String
    @Option var configuration = "Debug"
    @Option(help: "Maximum concurrent Xcode build jobs.") var jobs: Int?
    @Flag(help: "Stop after installing, for a following capture.") var noLaunch = false
    @Option(name: .customLong("device"), help: "Repeat for several devices.") var devices: [String]
    @Option(name: .customLong("arg"), parsing: .unconditionalSingleValue, help: "A launch argument; repeat.") var args: [String] = []
    @OptionGroup var output: OutputOptions
    func run() throws {
        let request = BuildRequest(path: project, scheme: scheme, configuration: configuration, jobs: jobs)
        let (app, launches) = try Xcode().runApp(request, devices: devices, args: args, launch: !noLaunch)
        struct Reply: Encodable { let app: BuiltApp; let launches: [LaunchResult] }
        try output.printResult(Reply(app: app, launches: launches), human: (
            ["Built \(app.bundleID) in \(String(format: "%.0f", app.seconds)) s: \(app.appPath)"] +
            launches.map { "  \($0.device): " + ($0.error.map { "failed: \($0)" } ?? (noLaunch ? "installed" : "pid \($0.pid.map(String.init) ?? "?")")) }
        ).joined(separator: "\n"))
    }
}

struct Capture: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Relaunch an installed app and screenshot it across devices and variants.",
        discussion: "A variant is device[,appearance=dark][,size=accessibility-large][,locale=pt-BR]. Devices run in parallel.")
    @Option var bundle: String
    @Option(name: .customLong("variant"), help: "Repeat for each cell.") var variants: [String]
    @Option(name: .customLong("arg"), parsing: .unconditionalSingleValue, help: "A launch argument; repeat.") var args: [String] = []
    @Option(name: .customLong("wait-for")) var waitFor: String?
    @Option var settle: Double?
    @Flag(name: .customLong("clean-status-bar")) var cleanStatusBar = false
    @Option(name: .customLong("out")) var outDir: String
    @OptionGroup var output: OutputOptions
    func run() throws {
        let parsed = try variants.map { spec -> CaptureVariant in
            var parts = spec.split(separator: ",").map(String.init)
            guard !parts.isEmpty else { throw ValidationError("Empty variant.") }
            var variant = CaptureVariant(device: parts.removeFirst())
            for part in parts {
                let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2 else { throw ValidationError("Bad variant option: \(part)") }
                switch kv[0] {
                case "appearance": variant.appearance = kv[1]
                case "size": variant.contentSize = kv[1]
                case "locale": variant.locale = kv[1]
                default: throw ValidationError("Unknown variant option: \(kv[0])")
                }
            }
            return variant
        }
        var request = CaptureRequest(bundleID: bundle, variants: parsed, outDir: outDir)
        request.args = args
        request.waitForText = waitFor
        request.settle = settle
        request.cleanStatusBar = cleanStatusBar
        let results = try Xcode().capture(request)
        try output.printResult(results, human: results.map {
            "\($0.variant.label): " + ($0.path ?? "failed: \($0.error ?? "unknown")") + String(format: " (%.1f s)", $0.seconds)
        }.joined(separator: "\n"))
    }
}

struct ScreenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "screen", abstract: "Show the settled screen as one line per element, with refs to act on.",
        discussion: "Act on a ref with tap --ref or type --ref. Refs stay valid until the next screen read.")
    @OptionGroup var target: Target
    @Option(help: "Parse a saved axe describe-ui JSON file instead of the device.") var axeJSON: String?
    func run() throws {
        let screen: Screen
        if let axeJSON {
            screen = try Screen(axe: Data(contentsOf: URL(fileURLWithPath: axeJSON)))
        } else {
            let sim = try Xcode().simulator(target.device)
            screen = try AgentLoop(udid: sim.udid, driver: AXe(simulator: sim)).screen()
        }
        try target.output.printResult(screen, human: screen.compact)
    }
}
