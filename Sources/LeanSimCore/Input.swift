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

/// How far an action got when it failed, so an agent does not repeat a purchase or a submission.
public enum InputError: Error, CustomStringConvertible, LocalizedError {
    /// Nothing reached the device: safe to retry.
    case notSent(String)
    /// The sender timed out or failed partway: the device may have received the input.
    case uncertain(String)
    /// The action went through, but the screen after it could not be read.
    case sent(String)

    public var errorDescription: String? { description }
    public var description: String {
        switch self {
        case .notSent(let detail):
            "Input not sent; it is safe to retry. \(detail)"
        case .uncertain(let detail):
            "Input result uncertain: it may have reached the device. Check with screen before repeating it. \(detail)"
        case .sent(let detail):
            "Input sent, but the screen after it could not be read. Do not repeat it; call screen. \(detail)"
        }
    }
}

public protocol InputDriver: Sendable {
    func send(_ input: Input) throws
    func uiTree(timeout: Double) throws -> Data
    /// The same tree, already parsed.
    func uiTreeObject(timeout: Double) throws -> Any
}

extension InputDriver {
    public func uiTreeObject(timeout: Double) throws -> Any {
        try JSONSerialization.jsonObject(with: uiTree(timeout: timeout))
    }

    /// Sends an input, reporting a failure as not sent or uncertain. Errors the driver
    /// raises before running anything (`LeanSimError.invalid`) pass through.
    func deliver(_ input: Input) throws {
        do { try send(input) }
        catch let error as InputError { throw error }
        catch LeanSimError.invalid(let message) { throw LeanSimError.invalid(message) }
        catch let error as LeanSimError {
            // Status -1: the tool could not be started.
            if case .command(_, -1, _) = error { throw InputError.notSent(error.description) }
            throw InputError.uncertain(error.description)
        }
        catch { throw InputError.uncertain(error.localizedDescription) }
    }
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
