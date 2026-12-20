import Foundation

public enum TapTarget: Sendable {
    case point(Double, Double)
    case checkBox(Double, Double)
    case id(String)
    case label(String)

    public init(x: Double?, y: Double?, id: String?, label: String?) throws {
        switch (x, y, id, label) {
        case (let x?, let y?, nil, nil): self = .point(x, y)
        case (nil, nil, let id?, nil) where !id.isEmpty: self = .id(id)
        case (nil, nil, nil, let label?) where !label.isEmpty: self = .label(label)
        default: throw LeanSimError.invalid("Specify exactly one of (x, y), id or label.")
        }
    }
}

public enum HardwareButton: String, Sendable, CaseIterable {
    case home, lock, siri
}

public enum Input: Sendable {
    case tap(TapTarget)
    case swipe(startX: Double, startY: Double, endX: Double, endY: Double, duration: Double)
    case type(String)
    case button(HardwareButton)
}

public protocol InputDriver: Sendable {
    func send(_ input: Input) throws
    func uiTree(timeout: Double) throws -> Data
}

public struct AXe: InputDriver {
    let command: Command
    let udid: String

    public init(simulator: Simulator) throws {
        var env = simulator.xcode.runner.environment
        env.removeValue(forKey: "AXE_DEVICE_SET_PATH")
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        let locations = path + ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let axe = locations.map({ $0 + "/axe" }).first(where: FileManager.default.isExecutableFile) else {
            throw LeanSimError.invalid("AXe not found. Install cameroncooke/axe/axe with Homebrew.")
        }
        command = Command(executable: axe, environment: env)
        udid = simulator.udid
    }

    public func send(_ input: Input) throws {
        let args: [String]
        switch input {
        case .tap(.point(let x, let y)): args = ["tap", "-x", String(x), "-y", String(y)]
        case .tap(.checkBox(let x, let y)): args = ["tap", "-x", String(x), "-y", String(y), "--hold", "0.15"]
        case .tap(.id(let id)): args = ["tap", "--id=\(id)"]
        case .tap(.label(let label)): args = ["tap", "--label=\(label)"]
        case let .swipe(x, y, endX, endY, duration):
            guard duration.isFinite && duration > 0 else { throw LeanSimError.invalid("Duration must be positive.") }
            args = ["swipe", "--start-x", String(x), "--start-y", String(y),
                    "--end-x", String(endX), "--end-y", String(endY), "--duration", String(duration)]
        case .type(let text):
            _ = try command.run(["type", "--udid", udid, "--", text])
            return
        case .button(let button): args = ["button", button.rawValue]
        }
        _ = try command.run(args + ["--udid", udid])
    }
}
