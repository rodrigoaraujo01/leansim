import Foundation

public enum LeanSimError: Error, CustomStringConvertible, LocalizedError {
    case invalid(String)
    case command(tool: String, status: Int32, stderr: String)
    case timedOut(tool: String, stderr: String)
    case malformed(tool: String, reason: String, stderr: String)

    public var errorDescription: String? { description }
    public var description: String {
        switch self {
        case .invalid(let message): message
        case let .command(tool, status, stderr): "\(tool) exited \(status): \(stderr)"
        case let .timedOut(tool, stderr): "\(tool) timed out. \(stderr)"
        case let .malformed(tool, reason, stderr): "Invalid \(tool) output: \(reason). \(stderr)"
        }
    }
}

struct Output {
    let data: Data
    let stderr: String
    var text: String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }

    func decode<T: Decodable>(_ type: T.Type, tool: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw LeanSimError.malformed(tool: tool, reason: String(describing: error), stderr: stderr) }
    }
}

struct Command: Sendable {
    let executable: String
    let environment: [String: String]

    func run(_ arguments: [String], env: [String: String] = [:], timeout: Double = 60) throws -> Output {
        // Spool both streams independently. A large log or AX tree must never block
        // the child on a full pipe, nor can it write directly to the MCP transport.
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: dir) }
        func stream(_ name: String) throws -> FileHandle {
            let url = dir.appendingPathComponent(name)
            try Data().write(to: url)
            return try FileHandle(forUpdating: url)
        }
        let stdout = try stream("out")
        let stderr = try stream("err")
        let process = Process()
        let executableURL = URL(fileURLWithPath: executable)
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment.merging(env) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        let tool = [executableURL.lastPathComponent] + arguments.prefix(executable == "/usr/bin/xcrun" ? 2 : 1)
        let name = tool.joined(separator: " ")
        do { try process.run() }
        catch { throw LeanSimError.command(tool: name, status: -1, stderr: error.localizedDescription) }
        let expired = finished.wait(timeout: .now() + timeout) == .timedOut
        if expired && process.isRunning {
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut && process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        try stderr.seek(toOffset: 0)
        let diagnostic = String(decoding: try stderr.readToEnd() ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if expired { throw LeanSimError.timedOut(tool: name, stderr: diagnostic) }
        guard process.terminationStatus == 0 else {
            // Tools like xcodebuild report errors on stdout: keep those lines.
            try stdout.seek(toOffset: 0)
            let out = String(decoding: try stdout.readToEnd() ?? Data(), as: UTF8.self)
            let errors = out.split(separator: "\n").filter { $0.contains("error:") || $0.contains("** BUILD FAILED") }
            let detail = ([diagnostic] + errors.prefix(20).map(String.init)).filter { !$0.isEmpty }.joined(separator: "\n")
            throw LeanSimError.command(tool: name, status: process.terminationStatus, stderr: detail)
        }
        try stdout.seek(toOffset: 0)
        return Output(data: try stdout.readToEnd() ?? Data(), stderr: diagnostic)
    }
}

public struct Xcode: Sendable {
    public let developerDir: String
    let runner: Command
    /// Where CoreSimulator keeps the devices, and each device's `OverridesFile`.
    var devicesRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Developer/CoreSimulator/Devices")
    var overridesRoot = OverridesFile.defaultRoot

    public init() throws {
        let environment = ProcessInfo.processInfo.environment
        let selected = Command(executable: "/usr/bin/xcode-select", environment: environment)
        let path = try Self.discover(override: environment["DEVELOPER_DIR"],
                                     selected: { try? selected.run(["-p"]).text },
                                     applications: URL(fileURLWithPath: "/Applications"))
        self.init(developerDir: path, executable: "/usr/bin/xcrun")
    }

    init(developerDir: String, executable: String) {
        self.developerDir = developerDir
        var environment = ProcessInfo.processInfo.environment
        environment["DEVELOPER_DIR"] = developerDir
        runner = Command(executable: executable, environment: environment)
    }

    static func discover(override: String?, selected: () -> String?, applications: URL) throws -> String {
        func developer(_ path: String) -> String? {
            let path = URL(fileURLWithPath: path).path
            let dir = path.hasSuffix(".app") ? path + "/Contents/Developer" : path
            return FileManager.default.isExecutableFile(atPath: dir + "/usr/bin/simctl") ? dir : nil
        }
        if let override, !override.isEmpty {
            guard let path = developer(override) else {
                throw LeanSimError.invalid("DEVELOPER_DIR does not contain simctl: \(override)")
            }
            return path
        }
        if let path = selected().flatMap(developer) { return path }
        let apps = try FileManager.default.contentsOfDirectory(at: applications, includingPropertiesForKeys: nil)
        let candidates = apps.compactMap { url -> (String, String)? in
            guard url.lastPathComponent.hasPrefix("Xcode"), url.pathExtension == "app",
                  let dir = developer(url.path) else { return nil }
            let info = url.appendingPathComponent("Contents/Info.plist")
            let version = (try? Data(contentsOf: info)).flatMap {
                try? PropertyListDecoder().decode(Version.self, from: $0).CFBundleShortVersionString
            }
            return (dir, version ?? "0")
        }
        guard let newest = candidates.max(by: { $0.1.compare($1.1, options: .numeric) == .orderedAscending }) else {
            throw LeanSimError.invalid("No full Xcode found. Set DEVELOPER_DIR to Xcode.app/Contents/Developer.")
        }
        return newest.0
    }

    private struct Version: Decodable { let CFBundleShortVersionString: String }

    @discardableResult
    func xcrun(_ arguments: [String], timeout: Double = 60) throws -> Output {
        try runner.run(arguments, timeout: timeout)
    }

    @discardableResult
    func simctl(_ arguments: [String], env: [String: String] = [:], timeout: Double = 60) throws -> Output {
        try runner.run(["simctl"] + arguments, env: env, timeout: timeout)
    }
}
