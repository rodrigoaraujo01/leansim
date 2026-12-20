import CryptoKit
import Foundation

/// Build an app once for the simulator, then install and launch it on any number of devices.
public struct BuildRequest: Codable, Sendable {
    /// A .xcodeproj or .xcworkspace.
    public var path: String
    public var scheme: String
    public var configuration: String

    public init(path: String, scheme: String, configuration: String = "Debug") {
        self.path = path
        self.scheme = scheme
        self.configuration = configuration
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
    public func build(_ request: BuildRequest) throws -> BuiltApp {
        guard FileManager.default.fileExists(atPath: request.path) else {
            throw LeanSimError.invalid("No project or workspace at \(request.path).")
        }
        let start = ProcessInfo.processInfo.systemUptime
        try xcrun(request.arguments + ["build", "-quiet"], timeout: 1800)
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

    /// Build once, then on each device: boot if needed, install, relaunch. Devices run in parallel.
    public func runApp(_ request: BuildRequest, devices: [String], args: [String] = [],
                       env: [String: String] = [:]) throws -> (BuiltApp, [LaunchResult]) {
        let sims = try devices.map { try simulator($0) }
        let app = try build(request)
        let results = parallelMap(Array(zip(devices, sims))) { name, sim -> LaunchResult in
            do {
                try sim.bootIfNeeded()
                try sim.install(path: app.appPath)
                try? sim.terminate(bundle: app.bundleID)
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
