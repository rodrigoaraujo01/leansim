import Foundation
import LeanSimCore
import MCP

public enum LeanSimServer {
    /// With `allowAnyDevice`, tools act on every simulator on the Mac, not only on those leansim created.
    public static func run(allowAnyDevice: Bool = false) async throws {
        let dispatcher = try Dispatcher(xcode: Xcode(), allowAnyDevice: allowAnyDevice)
        let server = Server(name: "leansim", version: "0.1.0", capabilities: .init(tools: .init()))
        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: ToolSpec.all.map(\.tool))
        }
        await server.withMethodHandler(CallTool.self) { request in
            // Keep blocking child process waits off the cooperative thread pool.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: dispatcher.call(request.name, request.arguments ?? [:]))
                }
            }
        }
        try await server.start(transport: StdioTransport())
        await server.waitUntilCompleted()
        await server.stop()
    }
}

struct Dispatcher: Sendable {
    let xcode: Xcode
    var memory: any MemoryMeasuring = FootprintMeter()
    var driver: @Sendable (Simulator) throws -> any InputDriver = { try AXe(simulator: $0) }
    var screens = ScreenCache()
    var store = PoolStore()
    /// Off by default: an agent cannot erase, delete or change the user's own simulators.
    var allowAnyDevice = false

    func call(_ name: String, _ args: [String: Value]) -> CallTool.Result {
        do {
            guard let spec = ToolSpec.all.first(where: { $0.tool.name == name }) else {
                throw LeanSimError.invalid("Unknown tool: \(name)")
            }
            try spec.validate(args)
            if let bundle = args["bundle"]?.stringValue { try Simulator.validateBundle(bundle) }
            return try execute(name, args)
        } catch {
            return .init(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private func execute(_ name: String, _ args: [String: Value]) throws -> CallTool.Result {
        func text(_ value: String) -> CallTool.Result { .init(content: [.text(text: value, annotations: nil, _meta: nil)], isError: false) }
        func string(_ key: String) throws -> String {
            guard let value = args[key]?.stringValue else { throw LeanSimError.invalid("Missing \(key).") }
            return value
        }
        func number(_ key: String) -> Double? {
            args[key]?.doubleValue ?? args[key]?.intValue.map(Double.init)
        }
        if name == "run_app" {
            let devices = args["devices"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let resolved = try checkedDevices(devices, tool: name)
            let request = BuildRequest(path: try string("project"), scheme: try string("scheme"),
                                       configuration: args["configuration"]?.stringValue ?? "Debug",
                                       jobs: args["jobs"]?.intValue)
            let (app, launches) = try xcode.runApp(request, devices: devices,
                                                   args: args["args"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                                                   env: args["env"]?.objectValue?.compactMapValues(\.stringValue) ?? [:],
                                                   resolved: resolved, launch: args["launch"]?.boolValue ?? true)
            struct Reply: Encodable { let app: BuiltApp; let launches: [LaunchResult] }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try text(String(decoding: encoder.encode(Reply(app: app, launches: launches)), as: UTF8.self))
        }
        if name == "capture" { return try capture(args) }
        if name == "list_devices" {
            let devices = try xcode.listDevices(device: args["device"]?.stringValue)
            return try text(String(decoding: JSONEncoder().encode(devices), as: UTF8.self))
        }
        if name == "acquire" {
            var options = PoolOptions()
            options.earlyAccess = args["early_access"]?.boolValue ?? false
            let session = try xcode.acquire(model: string("model"), runtime: string("runtime"),
                                            enable: args["enable"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                                            locale: args["locale"]?.stringValue, owner: string("owner"), options: options, store: store)
            return try text(String(decoding: JSONEncoder.iso.encode(session), as: UTF8.self))
        }
        if name == "pool" {
            let status = try xcode.poolStatus(measure: args["measure"]?.boolValue ?? false, meter: memory, store: store)
            struct Reply: Encodable { let templates: [Pool.Template]; let slots: [Session]; let freeMemoryPercent, pressureLevel: Int? }
            return try text(String(decoding: JSONEncoder.iso.encode(
                Reply(templates: status.templates, slots: status.sessions, freeMemoryPercent: HostMemory.level, pressureLevel: HostMemory.pressure)), as: UTF8.self))
        }
        if name == "profile", args["action"] == "categories" {
            let categories = try Profile(path: string("profile")).categories
            return try text(String(decoding: JSONEncoder().encode(categories), as: UTF8.self))
        }
        let device = try string("device")
        let tier = args["tier"]?.stringValue.flatMap(Tier.init) ?? .safe
        let enable = args["enable"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if name == "create_lean_device" {
            let id = try xcode.createLeanDevice(name: device, model: string("model"), runtime: string("runtime"),
                                                profile: args["profile"]?.stringValue ?? "stock",
                                                tier: tier, enable: enable)
            try store.markManaged(id)
            return text(id)
        }
        if name == "release" {
            // Agents should not wait for the settling boot: do it in a detached process.
            let delete = args["delete"]?.boolValue ?? false
            let session = try xcode.release(device, lease: string("lease"), delete: delete, deferSettle: true, store: store)
            if !delete, let executable = Bundle.main.executablePath {
                try store.spawnSettle(executable: executable)
            }
            return try text(String(decoding: JSONEncoder.iso.encode(session), as: UTF8.self))
        }
        let sim = try xcode.simulator(device)
        try checkAccess(sim.udid, tool: name, lease: args["lease"]?.stringValue)
        func loop() throws -> AgentLoop { try AgentLoop(simulator: sim, driver: driver(sim), cache: screens) }
        let expected: ScreenExpectation? = try args["expect_text"] == nil && args["expect_id"] == nil ? nil :
            ScreenExpectation(text: args["expect_text"]?.stringValue, id: args["expect_id"]?.stringValue)
        switch name {
        case "profile":
            let status: ProfileStatus
            switch try string("action") {
            case "apply": status = try sim.apply(Profile(path: string("profile")), tier: tier, enable: enable)
            case "status": status = try sim.profileStatus()
            case "reset": status = try sim.resetProfile()
            default: throw LeanSimError.invalid("Unknown profile action.")
            }
            return try text(String(decoding: JSONEncoder().encode(status), as: UTF8.self))
        case "checkpoint":
            let store = CheckpointStore()
            switch args["action"]?.stringValue ?? "save" {
            case "list":
                let list = try store.list(udid: sim.udid)
                return try text(String(decoding: JSONEncoder.iso.encode(list), as: UTF8.self))
            case "delete":
                try store.delete(udid: sim.udid, name: string("name"))
                return text("deleted \(try string("name"))")
            default:
                let result = try sim.checkpoint(string("name"), replace: args["replace"]?.boolValue ?? false, store: store)
                return text(result.summary)
            }
        case "restore": return try text(sim.restore(string("name")).summary)
        case "clone":
            let id = try sim.clone(name: string("name"))
            try store.markManaged(id)
            return text(id)
        case "boot": try sim.boot()
        case "shutdown": try sim.shutdown()
        case "erase": try sim.erase()
        case "delete": try sim.delete()
        case "memory":
            let report = try memory.measure(udid: sim.udid)
            let limited = MemoryReport(udid: report.udid, processCount: report.processCount,
                                       totalBytes: report.totalBytes, processes: Array(report.processes.prefix(25)))
            return try text(String(decoding: JSONEncoder().encode(limited), as: UTF8.self))
        case "install_app": try sim.install(path: string("path"))
        case "launch":
            let arguments = args["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let env = args["env"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
            let agent = try loop()
            var launched = ""
            let screen = try agent.observe {
                let result = try agent.launch(sim, bundle: string("bundle"), args: arguments, env: env)
                launched = result.launched
                return result.screen
            }
            return text("launched \(launched)\n\(screen)")
        case "screen":
            let agent = try loop()
            let screen = try agent.observe { try agent.screen() }
            guard args["screenshot"]?.boolValue == true else { return text(screen) }
            let png = try sim.screenshot(path: nil, scale: 0.5)
            return .init(content: [.text(text: screen, annotations: nil, _meta: nil),
                                   .image(data: png.base64EncodedString(), mimeType: "image/png", annotations: nil, _meta: nil)],
                         isError: false)
        case "terminate": try sim.terminate(bundle: string("bundle"))
        case "uninstall": try sim.uninstall(bundle: string("bundle"))
        case "open_url":
            let agent = try loop()
            return try text(agent.observe { try sim.openURL(string("url")); return try agent.screen() })
        case "logs":
            return try text(sim.appLogs(bundle: string("bundle"), lines: args["lines"]?.intValue ?? 100,
                                        all: args["all"]?.boolValue ?? false, since: args["since"]?.intValue).summary)
        case "crash_report":
            let bundle = args["bundle"]?.stringValue
            guard let report = try sim.latestCrash(bundle: bundle) else {
                return text("No crash report\(bundle.map { " for \($0)" } ?? "") from this device in the last 7 days.")
            }
            return text(report.summary)
        case "alert":
            let agent = try loop()
            let button = args["button"]?.stringValue
            var found: Screen.Alert?
            let screen = try agent.observe {
                let result = try agent.alert(button: button, wait: number("wait") ?? 0)
                found = result.alert
                return result.screen
            }
            if found == nil { return text("No alert on screen.\n\(screen)") }
            return text(screen)
        case "set":
            var settings = DeviceSettings()
            settings.appearance = args["appearance"]?.stringValue
            settings.contentSize = args["content_size"]?.stringValue
            settings.increaseContrast = args["increase_contrast"]?.boolValue
            settings.reduceMotion = args["reduce_motion"]?.boolValue
            settings.locale = args["locale"]?.stringValue
            settings.statusBar = args["status_bar"]?.stringValue
            settings.location = args["location"]?.stringValue
            return try text(sim.apply(settings).joined(separator: "\n"))
        case "permission":
            guard let action = try PermissionAction(rawValue: string("action")) else {
                throw LeanSimError.invalid("action is grant, revoke or reset.")
            }
            return try text(sim.permission(action, service: string("service"), bundle: args["bundle"]?.stringValue))
        case "app_data":
            guard let action = try AppDataAction(rawValue: string("action")) else {
                throw LeanSimError.invalid("Unknown app_data action.")
            }
            return try text(sim.appData(bundle: string("bundle"), action: action, path: args["path"]?.stringValue,
                                        container: args["container"]?.stringValue ?? "data",
                                        content: args["content"]?.stringValue, key: args["key"]?.stringValue,
                                        value: args["value"]?.stringValue, type: args["type"]?.stringValue,
                                        query: args["query"]?.stringValue))
        case "reset_app":
            return try text(sim.resetApp(bundle: string("bundle"), groups: args["groups"]?.boolValue ?? false,
                                         keychain: args["keychain"]?.boolValue ?? false).joined(separator: "\n"))
        case "screenshot":
            let png = try sim.screenshot(path: args["path"]?.stringValue, scale: number("scale") ?? 0.5)
            return .init(content: [.image(data: png.base64EncodedString(), mimeType: "image/png", annotations: nil, _meta: nil)], isError: false)
        case "ui_tree": return try text(String(decoding: driver(sim).uiTree(timeout: 30), as: UTF8.self))
        case "wait_for":
            try driver(sim).waitFor(text: args["text"]?.stringValue, id: args["id"]?.stringValue,
                                    timeout: number("timeout") ?? 10)
        case "tap":
            let agent = try loop()
            let hold = number("hold")
            let selectors = args.keys.filter { !$0.hasPrefix("expect_") && $0 != "hold" }.count
            if let ref = args["ref"]?.stringValue {
                guard selectors == 2 else { throw LeanSimError.invalid("Use ref alone.") }
                return try text(agent.observe { try agent.tap(ref: ref, hold: hold, expecting: expected) })
            }
            if let label = args["label"]?.stringValue {
                guard selectors == 2 else { throw LeanSimError.invalid("Use label alone.") }
                return try text(agent.observe { try agent.tap(label: label, hold: hold, expecting: expected) })
            }
            let target = try TapTarget(x: number("x"), y: number("y"), id: args["id"]?.stringValue,
                                       label: args["label"]?.stringValue)
            return try text(agent.observe { try agent.perform(hold.map { .press(target, seconds: $0) } ?? .tap(target), expecting: expected) })
        case "swipe":
            guard let x = number("start_x"), let y = number("start_y"),
                  let endX = number("end_x"), let endY = number("end_y") else {
                throw LeanSimError.invalid("Swipe requires start and end coordinates.")
            }
            let agent = try loop()
            return try text(agent.observe {
                try agent.perform(.swipe(startX: x, startY: y, endX: endX, endY: endY, duration: number("duration") ?? 1), expecting: expected)
            })
        case "type":
            let agent = try loop()
            return try text(agent.observe { try agent.type(string("text"), ref: args["ref"]?.stringValue, expecting: expected) })
        case "button":
            guard let button = try HardwareButton(rawValue: string("button")) else {
                throw LeanSimError.invalid("Unsupported button.")
            }
            let agent = try loop()
            return try text(agent.observe { try agent.perform(.button(button), expecting: expected) })
        default: throw LeanSimError.invalid("Unknown tool: \(name)")
        }
        return text("\(name) succeeded on \(sim.udid)")
    }

    /// The MCP server's boundary. Without --allow-any-device it acts only on devices leansim
    /// created; and a pool slot that someone acquired needs their lease for destructive tools.
    func checkAccess(_ udid: String, tool: String, lease: String?) throws {
        let pool = try store.read()
        if let slot = pool.slots.first(where: { $0.udid == udid }) {
            guard slot.transition == nil else { throw LeanSimError.invalid("Slot is busy. Retry shortly.") }
            if slot.cleanup == "pending", tool == "profile", let acquired = slot.acquired,
               Date().timeIntervalSince(acquired) < 90 {
                throw LeanSimError.invalid("Wait for late-job cleanup before modifying the profile.")
            }
        }
        if ToolSpec.leased.contains(tool), let slot = pool.slots.first(where: { $0.udid == udid }), let held = slot.lease {
            guard lease == held else {
                throw LeanSimError.invalid("\(slot.name) is held by \(slot.owner ?? "an agent"). Pass the lease that acquire returned to \(tool) it.")
            }
        }
        guard allowAnyDevice || pool.isManaged(udid) else {
            throw LeanSimError.invalid("\(udid) was not created by leansim. To protect your own simulators, the MCP server "
                + "only acts on devices it created (create_lean_device, clone, acquire). To use this one, run "
                + "`leansim adopt \(udid)`, or start the server with `leansim mcp --allow-any-device`.")
        }
    }

    /// Look the devices up once and check each. Act on the result, not on the selectors again.
    private func checkedDevices(_ selectors: [String], tool: String) throws -> [String: Device] {
        let resolved = try xcode.resolveDevices(selectors)
        for udid in Set(resolved.values.map(\.udid)).sorted() { try checkAccess(udid, tool: tool, lease: nil) }
        return resolved
    }

    private func capture(_ args: [String: Value]) throws -> CallTool.Result {
        let variants = try (args["variants"]?.arrayValue ?? []).map { item -> CaptureVariant in
            guard let object = item.objectValue, let device = object["device"]?.stringValue, !device.isEmpty else {
                throw LeanSimError.invalid("Each variant needs a device.")
            }
            return CaptureVariant(device: device, appearance: object["appearance"]?.stringValue,
                                  contentSize: object["content_size"]?.stringValue, locale: object["locale"]?.stringValue)
        }
        let resolved = try checkedDevices(variants.map(\.device), tool: "capture")
        let out = args["out_dir"]?.stringValue ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("leansim-capture-\(UUID().uuidString)").path
        guard let bundle = args["bundle"]?.stringValue else { throw LeanSimError.invalid("Missing bundle.") }
        var request = CaptureRequest(bundleID: bundle, variants: variants, outDir: out)
        request.args = args["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
        request.env = args["env"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
        request.waitForText = args["wait_for_text"]?.stringValue
        request.settle = args["settle"]?.doubleValue ?? args["settle"]?.intValue.map(Double.init)
        request.cleanStatusBar = args["clean_status_bar"]?.boolValue ?? false
        return try Self.captureReply(xcode.capture(request, resolved: resolved),
                                     scale: args["scale"]?.doubleValue ?? args["scale"]?.intValue.map(Double.init) ?? 0.4,
                                     previews: args["previews"]?.boolValue ?? true)
    }

    /// Without previews, only labels and paths: the images are neither read nor encoded.
    static func captureReply(_ results: [CaptureResult], scale: Double, previews: Bool) throws -> CallTool.Result {
        var content: [Tool.Content] = []
        for result in results {
            let label = result.variant.label
            if let path = result.path {
                content.append(.text(text: "\(label): \(path) (\(String(format: "%.1f", result.seconds)) s)", annotations: nil, _meta: nil))
                guard previews else { continue }
                let png = try downscalePNG(try Data(contentsOf: URL(fileURLWithPath: path)), scale: scale)
                content.append(.image(data: png.base64EncodedString(), mimeType: "image/png", annotations: nil, _meta: nil))
            } else {
                content.append(.text(text: "\(label): failed: \(result.error ?? "unknown")", annotations: nil, _meta: nil))
            }
        }
        return .init(content: content, isError: results.allSatisfy { $0.path == nil })
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
