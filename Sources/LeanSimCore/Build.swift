import CryptoKit
import Foundation

/// Build an app once for the simulator, then install and launch it on any number of devices.
public struct BuildRequest: Codable, Sendable {
    /// A .xcodeproj or .xcworkspace.
    public var path: String
    public var scheme: String
    public var configuration: String
    /// xcodebuild's -jobs. Nil leaves the parallelism to Xcode.
    public var jobs: Int?

    public init(path: String, scheme: String, configuration: String = "Debug", jobs: Int? = nil) {
        self.path = path
        self.scheme = scheme
        self.configuration = configuration
        self.jobs = jobs
    }

    var containerFlag: String { path.hasSuffix(".xcworkspace") ? "-workspace" : "-project" }

    /// One DerivedData per project and scheme, outside the project, so repeated
    /// builds are incremental and never fight Xcode's own DerivedData.
    var derivedData: String {
        let key = SHA256.hash(data: Data((URL(fileURLWithPath: path).standardized.path + "|" + scheme).utf8))
            .prefix(6).map { String(format: "%02x", $0) }.joined()
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("leansim/DerivedData/\(scheme)-\(key)").path
    }

    var arguments: [String] {
        ["xcodebuild", containerFlag, path, "-scheme", scheme, "-configuration", configuration,
         "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", derivedData]
    }

    var buildArguments: [String] { arguments + (jobs.map { ["-jobs", "\($0)"] } ?? []) + ["build", "-quiet"] }
}

public struct BuiltApp: Codable, Sendable {
    public let appPath: String
    public let bundleID: String
    public let seconds: Double
}

public struct LaunchResult: Codable, Sendable {
    public let device: String
    public let udid: String
    public let pid: Int?
    public let error: String?
}

extension Xcode {
    /// Waits its turn: one build per DerivedData, and a few at once on the whole Mac.
    public func build(_ request: BuildRequest) throws -> BuiltApp {
        let lock = try BuildLocks.derivedData(request)
        defer { lock.unlock() }
        return try buildLocked(request)
    }

    /// The caller holds the DerivedData lock. `seconds` leaves out the time spent queueing.
    private func buildLocked(_ request: BuildRequest) throws -> BuiltApp {
        if let jobs = request.jobs, jobs < 1 { throw LeanSimError.invalid("jobs must be at least 1.") }
        guard FileManager.default.fileExists(atPath: request.path) else {
            throw LeanSimError.invalid("No project or workspace at \(request.path).")
        }
        let slot = try BuildLocks.slot()
        defer { slot.unlock() }
        let start = ProcessInfo.processInfo.systemUptime
        try xcrun(request.buildArguments, timeout: 1800)
        let settings = try xcrun(request.arguments + ["-showBuildSettings", "-json"], timeout: 120)
        let app = try Self.application(fromBuildSettings: settings.data)
        return BuiltApp(appPath: app.path, bundleID: app.bundleID,
                        seconds: ProcessInfo.processInfo.systemUptime - start)
    }

    /// The scheme's application target among `-showBuildSettings -json` entries.
    static func application(fromBuildSettings data: Data) throws -> (path: String, bundleID: String) {
        struct Entry: Decodable { let target: String; let buildSettings: [String: String] }
        let entries: [Entry]
        do { entries = try JSONDecoder().decode([Entry].self, from: data) }
        catch { throw LeanSimError.malformed(tool: "xcodebuild -showBuildSettings", reason: "\(error)", stderr: "") }
        guard let app = entries.first(where: { $0.buildSettings["PRODUCT_TYPE"] == "com.apple.product-type.application" }),
              let dir = app.buildSettings["TARGET_BUILD_DIR"], let wrapper = app.buildSettings["WRAPPER_NAME"],
              let bundle = app.buildSettings["PRODUCT_BUNDLE_IDENTIFIER"] else {
            throw LeanSimError.invalid("The scheme builds no iOS application target.")
        }
        return (dir + "/" + wrapper, bundle)
    }

    /// Look up several devices in one inventory, keyed by selector. Check access on the result and
    /// pass it on, so the devices acted on are the ones checked.
    public func resolveDevices(_ selectors: [String]) throws -> [String: Device] {
        guard !selectors.isEmpty else { return [:] }
        let inventory = try inventory()
        return try Dictionary(uniqueKeysWithValues: Set(selectors).map { ($0, try inventory.resolve($0)) })
    }

    /// Build once, then on each device: boot if needed, install, relaunch. Devices run in parallel.
    /// `resolved` comes from resolveDevices. Without `launch`, stop once installed, as when capture
    /// launches the app next.
    public func runApp(_ request: BuildRequest, devices: [String], args: [String] = [],
                       env: [String: String] = [:], resolved: [String: Device]? = nil,
                       launch: Bool = true) throws -> (BuiltApp, [LaunchResult]) {
        let known = try resolved ?? resolveDevices(devices)
        let targets = try devices.map { name -> (String, Simulator) in
            guard let device = known[name] else { throw LeanSimError.invalid("Unresolved simulator: \(name)") }
            return (name, Simulator(xcode: self, udid: device.udid))
        }
        let lock = try BuildLocks.derivedData(request)
        defer { lock.unlock() }
        let app = try buildLocked(request)
        // A build can take minutes: look at the devices' states again, once for all of them.
        let booted = Set(((try? listDevices()) ?? Array(known.values)).filter { $0.state == "Booted" }.map(\.udid))
        let failures = parallelMap(targets) { _, sim -> String? in
            do {
                if !booted.contains(sim.udid) { try sim.boot() }
                try sim.install(path: app.appPath)
                return nil
            } catch { return error.localizedDescription }
        }
        lock.unlock()
        let results = parallelMap(Array(zip(targets, failures))) { target, failure -> LaunchResult in
            let (name, sim) = target
            guard failure == nil, launch else { return LaunchResult(device: name, udid: sim.udid, pid: nil, error: failure) }
            do {
                // launch terminates a running copy itself.
                let out = try sim.launch(bundle: app.bundleID, args: args, env: env)
                return LaunchResult(device: name, udid: sim.udid, pid: Int(out.split(separator: " ").last ?? ""), error: nil)
            } catch {
                return LaunchResult(device: name, udid: sim.udid, pid: nil, error: error.localizedDescription)
            }
        }
        return (app, results)
    }
}

extension Simulator {
    public func state() throws -> String { try xcode.listDevices(device: udid)[0].state }

    public func bootIfNeeded() throws {
        if try state() != "Booted" { try boot() }
    }
}

/// Run `body` over items concurrently, keeping order.
func parallelMap<T: Sendable, R: Sendable>(_ items: [T], _ body: @Sendable (T) -> R) -> [R] {
    let box = ResultBox<R>(count: items.count)
    DispatchQueue.concurrentPerform(iterations: items.count) { box.set($0, body(items[$0])) }
    return box.values
}

final class ResultBox<R>: @unchecked Sendable {
    private var slots: [R?]
    private let lock = NSLock()
    init(count: Int) { slots = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: R) { lock.lock(); slots[index] = value; lock.unlock() }
    var values: [R] { lock.lock(); defer { lock.unlock() }; return slots.map { $0! } }
}
