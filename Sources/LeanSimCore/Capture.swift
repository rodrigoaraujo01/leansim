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
    /// Wait for this text in the accessibility tree before capturing; otherwise wait `settle` seconds.
    public var waitForText: String?
    public var settle: Double = 2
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
    public func capture(_ request: CaptureRequest) throws -> [CaptureResult] {
        guard !request.variants.isEmpty else { throw LeanSimError.invalid("No variants to capture.") }
        try FileManager.default.createDirectory(atPath: request.outDir, withIntermediateDirectories: true)
        var order: [String] = []
        var groups: [String: [(Int, CaptureVariant)]] = [:]
        for (index, variant) in request.variants.enumerated() {
            let udid = try simulator(variant.device).udid
            if groups[udid] == nil { order.append(udid) }
            groups[udid, default: []].append((index, variant))
        }
        let grouped = order.map { groups[$0]! }
        let perDevice = parallelMap(Array(zip(order, grouped))) { udid, items in
            let sim = Simulator(xcode: self, udid: udid)
            // A capture leaves the device as it found it: an agent that captured at an
            // accessibility size should not find the next test's rows pushed off screen.
            try? sim.bootIfNeeded()
            let appearance = try? sim.xcode.simctl(["ui", udid, "appearance"]).text
            let size = try? sim.xcode.simctl(["ui", udid, "content_size"]).text
            defer {
                if let appearance, ["light", "dark"].contains(appearance) { try? sim.setAppearance(appearance) }
                if let size, Simulator.contentSizes.contains(size) { try? sim.setContentSize(size) }
                if request.cleanStatusBar { _ = try? sim.xcode.simctl(["status_bar", udid, "clear"]) }
            }
            return items.map { index, variant in (index, sim.capture(variant, request)) }
        }
        return perDevice.flatMap { $0 }.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

extension Simulator {
    func capture(_ variant: CaptureVariant, _ request: CaptureRequest) -> CaptureResult {
        let start = ProcessInfo.processInfo.systemUptime
        func done(_ path: String?, _ error: String?) -> CaptureResult {
            CaptureResult(variant: variant, path: path, seconds: ProcessInfo.processInfo.systemUptime - start, error: error)
        }
        do {
            try bootIfNeeded()
            if let appearance = variant.appearance { try setAppearance(appearance) }
            if let size = variant.contentSize { try setContentSize(size) }
            if request.cleanStatusBar { try cleanStatusBar() }
            try? terminate(bundle: request.bundleID)
            _ = try launch(bundle: request.bundleID, args: request.args + variant.localeArguments, env: request.env)
            if let text = request.waitForText {
                try AXe(simulator: self).waitFor(text: text, timeout: request.timeout)
            }
            Thread.sleep(forTimeInterval: request.settle)
            let path = URL(fileURLWithPath: request.outDir).appendingPathComponent(variant.label + ".png").path
            try screenshot(path: path)
            return done(path, nil)
        } catch {
            return done(nil, error.localizedDescription)
        }
    }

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
