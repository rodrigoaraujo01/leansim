import Foundation

/// One cell of a capture: a device and how it should look.
public struct CaptureVariant: Codable, Sendable {
    public var device: String
    /// light | dark
    public var appearance: String?
    /// A simctl content size: extra-small … extra-extra-extra-large, accessibility-medium … accessibility-extra-extra-extra-large.
    public var contentSize: String?
    /// A BCP-47 language such as "pt-BR" or "en". Passed to the app as launch arguments,
    /// so the device itself is not reconfigured or rebooted.
    public var locale: String?

    public init(device: String, appearance: String? = nil, contentSize: String? = nil, locale: String? = nil) {
        self.device = device
        self.appearance = appearance
        self.contentSize = contentSize
        self.locale = locale
    }

    public var label: String {
        [device, locale, appearance, contentSize].compactMap { $0 }.joined(separator: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
    }

    /// -AppleLanguages (pt-BR) -AppleLocale pt_BR
    var localeArguments: [String] {
        guard let locale, !locale.isEmpty else { return [] }
        let parts = locale.split(whereSeparator: { $0 == "-" || $0 == "_" })
        var args = ["-AppleLanguages", "(\(locale))"]
        if parts.count >= 2 { args += ["-AppleLocale", "\(parts[0])_\(parts[parts.count - 1].uppercased())"] }
        return args
    }
}

public struct CaptureRequest: Codable, Sendable {
    public var bundleID: String
    public var variants: [CaptureVariant]
    public var args: [String] = []
    public var env: [String: String] = [:]
    /// Wait for this text in the accessibility tree before capturing.
    public var waitForText: String?
    /// Seconds to wait before capturing, after `waitForText` if given. When nil: with `waitForText`,
    /// until two frames match (at most about 2 s); without it, 2 seconds.
    public var settle: Double?
    public var timeout: Double = 30
    /// 9:41, full bars, charged — what App Store screenshots use.
    public var cleanStatusBar: Bool = false
    public var outDir: String

    public init(bundleID: String, variants: [CaptureVariant], outDir: String) {
        self.bundleID = bundleID
        self.variants = variants
        self.outDir = outDir
    }
}

public struct CaptureResult: Codable, Sendable {
    public let variant: CaptureVariant
    public let path: String?
    public let seconds: Double
    public let error: String?
}

extension Xcode {
    /// Devices run in parallel; variants on one device run one after another.
    /// `resolved` comes from resolveDevices; without it the devices are looked up here, once.
    public func capture(_ request: CaptureRequest, resolved: [String: Device]? = nil) throws -> [CaptureResult] {
        try capture(request, resolved: resolved) { sim, args in
            _ = try sim.launch(bundle: request.bundleID, args: args, env: request.env)
        }
    }

    func capture(_ request: CaptureRequest, resolved: [String: Device]?,
                 launch: @escaping CaptureSession.Launch) throws -> [CaptureResult] {
        guard !request.variants.isEmpty else { throw LeanSimError.invalid("No variants to capture.") }
        try FileManager.default.createDirectory(atPath: request.outDir, withIntermediateDirectories: true)
        let known = try resolved ?? resolveDevices(request.variants.map(\.device))
        var order: [Device] = []
        var groups: [String: [(Int, CaptureVariant)]] = [:]
        for (index, variant) in request.variants.enumerated() {
            guard let device = known[variant.device] else {
                throw LeanSimError.invalid("Unresolved simulator: \(variant.device)")
            }
            if groups[device.udid] == nil { order.append(device) }
            groups[device.udid, default: []].append((index, variant))
        }
        let grouped = order.map { groups[$0.udid]! }
        let perDevice = parallelMap(Array(zip(order, grouped))) { device, items -> [(Int, CaptureResult)] in
            let sim = Simulator(xcode: self, udid: device.udid)
            let start = ProcessInfo.processInfo.systemUptime
            do { if device.state != "Booted" { try sim.boot() } }
            catch {
                let seconds = ProcessInfo.processInfo.systemUptime - start
                return items.map {
                    ($0.0, CaptureResult(variant: $0.1, path: nil, seconds: seconds, error: error.localizedDescription))
                }
            }
            var session = CaptureSession(sim: sim, request: request, launch: launch)
            defer { session.restore() }
            return items.map { index, variant in (index, session.capture(variant)) }
        }
        return perDevice.flatMap { $0 }.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

/// The captures on one booted device. It leaves the device as it found it: an agent that captured
/// at an accessibility size should not find the next test's rows pushed off screen.
struct CaptureSession {
    typealias Launch = @Sendable (Simulator, [String]) throws -> Void

    let sim: Simulator
    let request: CaptureRequest
    let launch: Launch
    /// As found. A variant that omits a setting gets this, not what the variant before it set.
    private var foundAppearance: String?
    private var foundContentSize: String?
    /// As last set; nil when unknown.
    private var appearance: String?
    private var contentSize: String?
    private var statusBarIsClean = false

    init(sim: Simulator, request: CaptureRequest, launch: @escaping Launch) {
        self.sim = sim
        self.request = request
        self.launch = launch
        readSettings()
    }

    private mutating func readSettings() {
        appearance = (try? sim.xcode.simctl(["ui", sim.udid, "appearance"]).text)
            .flatMap { ["light", "dark"].contains($0) ? $0 : nil }
        contentSize = (try? sim.xcode.simctl(["ui", sim.udid, "content_size"]).text)
            .flatMap { Simulator.contentSizes.contains($0) ? $0 : nil }
        foundAppearance = foundAppearance ?? appearance
        foundContentSize = foundContentSize ?? contentSize
        statusBarIsClean = false
    }

    private mutating func set(appearance newAppearance: String?, contentSize newSize: String?) throws {
        if let newAppearance, newAppearance != appearance {
            appearance = nil
            try sim.setAppearance(newAppearance)
            appearance = newAppearance
        }
        if let newSize, newSize != contentSize {
            contentSize = nil
            try sim.setContentSize(newSize)
            contentSize = newSize
        }
    }

    mutating func restore() {
        try? set(appearance: foundAppearance, contentSize: nil)
        try? set(appearance: nil, contentSize: foundContentSize)
        if request.cleanStatusBar { _ = try? sim.xcode.simctl(["status_bar", sim.udid, "clear"]) }
    }

    mutating func capture(_ variant: CaptureVariant) -> CaptureResult {
        let start = ProcessInfo.processInfo.systemUptime
        func done(_ path: String?, _ error: String?) -> CaptureResult {
            CaptureResult(variant: variant, path: path, seconds: ProcessInfo.processInfo.systemUptime - start, error: error)
        }
        do { return done(try shoot(variant), nil) }
        catch {
            // The device was booted when it was looked up. Only if it has gone down since, boot it and try again.
            guard let state = try? sim.state(), state != "Booted" else { return done(nil, error.localizedDescription) }
        }
        do {
            try sim.boot()
            readSettings()
            return done(try shoot(variant), nil)
        } catch { return done(nil, error.localizedDescription) }
    }

    private mutating func shoot(_ variant: CaptureVariant) throws -> String {
        try set(appearance: variant.appearance ?? foundAppearance, contentSize: variant.contentSize ?? foundContentSize)
        if request.cleanStatusBar, !statusBarIsClean {
            try sim.cleanStatusBar()
            statusBarIsClean = true
        }
        // launch terminates a running copy itself.
        try launch(sim, request.args + variant.localeArguments)
        if let text = request.waitForText {
            try AXe(simulator: sim).waitFor(text: text, timeout: request.timeout)
        }
        let path = URL(fileURLWithPath: request.outDir).appendingPathComponent(variant.label + ".png").path
        if request.settle == nil, request.waitForText != nil {
            let png = try Self.stableFrame { try sim.screenshot() }
            try png.write(to: Simulator.screenshotDestination(path), options: .atomic)
        } else {
            Thread.sleep(forTimeInterval: request.settle ?? 2)
            try sim.screenshot(path: path)
        }
        return path
    }

    /// The first frame equal to the one before it, or the last taken when the screen keeps moving.
    static func stableFrame(timeout: Double = 2, interval: Double = 0.25, take: () throws -> Data) rethrows -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var last = try take()
        while ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: interval)
            let next = try take()
            if next == last { return next }
            last = next
        }
        return last
    }
}

extension Simulator {
    public func setAppearance(_ value: String) throws {
        guard ["light", "dark"].contains(value) else { throw LeanSimError.invalid("appearance is light or dark.") }
        try xcode.simctl(["ui", udid, "appearance", value])
    }

    public static let contentSizes = [
        "extra-small", "small", "medium", "large", "extra-large", "extra-extra-large", "extra-extra-extra-large",
        "accessibility-medium", "accessibility-large", "accessibility-extra-large",
        "accessibility-extra-extra-large", "accessibility-extra-extra-extra-large",
    ]

    public func setContentSize(_ value: String) throws {
        guard Self.contentSizes.contains(value) else {
            throw LeanSimError.invalid("content_size is one of \(Self.contentSizes.joined(separator: ", ")).")
        }
        try xcode.simctl(["ui", udid, "content_size", value])
    }

    public func cleanStatusBar() throws {
        try xcode.simctl(["status_bar", udid, "override", "--time", "9:41", "--dataNetwork", "wifi",
                          "--wifiMode", "active", "--wifiBars", "3", "--cellularMode", "active",
                          "--cellularBars", "4", "--batteryState", "charged", "--batteryLevel", "100"])
    }
}
