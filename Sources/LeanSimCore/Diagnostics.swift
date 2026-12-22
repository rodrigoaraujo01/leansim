import Darwin
import Foundation

/// What leansim knows about the last time it launched an app on a device: where its
/// stdout and stderr went, its pid and when. Plain `simctl launch` drops both streams,
/// and `print` is how many apps log.
public struct LaunchRecord: Codable, Sendable {
    public let bundle, executable: String
    public let pid: Int
    public let launched: Date
    public let stdout, stderr: String

    static func directory(udid: String, bundle: String) throws -> URL {
        try Simulator.validateBundle(bundle)
        guard UUID(uuidString: udid) != nil else { throw LeanSimError.invalid("Invalid UDID \(udid).") }
        return PoolStore().directory.appendingPathComponent("apps/\(udid)/\(bundle)")
    }

    static func load(udid: String, bundle: String) -> LaunchRecord? {
        guard let file = try? directory(udid: udid, bundle: bundle).appendingPathComponent("launch.json") else { return nil }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder.pool.decode(LaunchRecord.self, from: data)
    }
}

public struct AppLogs: Codable, Sendable {
    public let bundle: String
    public let pid: Int?
    public let launched: Date?
    public let running: Bool?
    public let stdout, stderr, oslog: [String]
    public let note: String?

    public var summary: String {
        var head = bundle
        if let pid { head += " (pid \(pid)" + (running == false ? ", exited)" : ", running)") }
        if let launched { head += " since launch at " + Self.time.string(from: launched) }
        var parts = [head]
        if let note { parts.append(note) }
        for (name, lines) in [("stdout", stdout), ("stderr", stderr), ("os_log", oslog)] where !lines.isEmpty {
            parts.append("── \(name) (\(lines.count) lines)\n" + lines.joined(separator: "\n"))
        }
        if stdout.isEmpty && stderr.isEmpty && oslog.isEmpty { parts.append("No output.") }
        return parts.joined(separator: "\n")
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

public struct CrashReport: Codable, Sendable {
    public let path: String
    public let process: String
    public let bundle: String?
    public let pid: Int
    public let time: String
    public let exception: String
    public let termination: String?
    /// Fatal error, assertion or exception reason, when the report has one.
    public let message: String?
    public let thread: String
    /// The crashed thread's top frames; app frames start with "›".
    public let frames: [String]

    public var summary: String {
        var lines = ["\(process) crashed at \(time) (pid \(pid))", exception]
        if let termination { lines.append("Termination: \(termination)") }
        if let message { lines.append("Message: \(message)") }
        lines.append("\(thread):")
        lines += frames
        lines.append("Report: \(path)")
        return lines.joined(separator: "\n")
    }
}

extension Simulator {
    func executable(bundle: String) throws -> String {
        let app = try xcode.simctl(["get_app_container", udid, bundle, "app"]).text
        let info = URL(fileURLWithPath: app).appendingPathComponent("Info.plist")
        guard let data = FileManager.default.contents(atPath: info.path),
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = plist["CFBundleExecutable"] as? String else {
            throw LeanSimError.invalid("Could not read \(bundle)'s executable name.")
        }
        return name
    }

    /// Launches with stdout and stderr captured to files and records the launch.
    /// A running copy is terminated first, so arguments and environment always apply.
    func launchCapturing(bundle: String, args: [String], env: [String: String]) throws -> String {
        let dir = try LaunchRecord.directory(udid: udid, bundle: bundle)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("stdout.log").path, err = dir.appendingPathComponent("stderr.log").path
        let executable = (try? executable(bundle: bundle)) ?? bundle
        let launched = Date()
        let output = try xcode.simctl(["launch", "--terminate-running-process", "--stdout=\(out)", "--stderr=\(err)",
                                       udid, bundle] + args, env: env)
        if let pid = output.text.split(separator: " ").last.flatMap({ Int($0) }) {
            let record = LaunchRecord(bundle: bundle, executable: executable, pid: pid, launched: launched, stdout: out, stderr: err)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(record).write(to: dir.appendingPathComponent("launch.json"), options: .atomic)
        }
        return output.text
    }

    /// The app's output since leansim last launched it: stdout, stderr, and os_log
    /// messages sent from inside its bundle (plus faults). `all` keeps every os_log
    /// message of the process. Without a launch record, the last `since` seconds of os_log.
    public func appLogs(bundle: String, lines: Int = 100, all: Bool = false, since: Int? = nil) throws -> AppLogs {
        guard (1...2000).contains(lines) else { throw LeanSimError.invalid("lines must be 1–2000.") }
        guard bundle.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil else {
            throw LeanSimError.invalid("Invalid bundle identifier.")
        }
        let record = LaunchRecord.load(udid: udid, bundle: bundle)
        let executable = try record?.executable ?? executable(bundle: bundle)
        guard executable.range(of: #"^[A-Za-z0-9 ._-]+$"#, options: .regularExpression) != nil else {
            throw LeanSimError.invalid("Unexpected executable name: \(executable)")
        }
        let process = record.map { "processID == \($0.pid)" } ?? "process == \"\(executable)\""
        let predicate = all ? process
            : "\(process) AND eventType == logEvent AND (senderImagePath CONTAINS \"/\(executable).app/\" OR messageType == fault)"
        var window: [String]
        if let since {
            guard (1...3600).contains(since) else { throw LeanSimError.invalid("since must be 1–3600 seconds.") }
            window = ["--last", "\(since)s"]
        } else if let record {
            let format = DateFormatter()
            format.dateFormat = "yyyy-MM-dd HH:mm:ss"
            window = ["--start", format.string(from: record.launched.addingTimeInterval(-1))]
        } else {
            window = ["--last", "300s"]
        }
        let output = try xcode.simctl(["spawn", udid, "log", "show", "--style", "compact", "--info", "--debug"]
                                   + window + ["--predicate", predicate], timeout: 60).data
        let oslog = Self.lastLines(output.suffix(Self.logWindow), more: output.count > Self.logWindow, count: lines) {
            !$0.hasPrefix("Timestamp") && !$0.hasPrefix("getpwuid")
        }
        let stdout = Self.tail(record?.stdout, count: lines), stderr = Self.tail(record?.stderr, count: lines)
        var notes: [String] = []
        if record == nil {
            notes.append("Not launched by leansim, so stdout and stderr were not captured; os_log from the last \(since ?? 300) s.")
        }
        let cut = [("stdout", stdout.cut), ("stderr", stderr.cut), ("os_log", oslog.cut)].filter { $0.1 }.map { $0.0 }
        if !cut.isEmpty {
            notes.append("Only the last \(Self.logWindow / 1024) KB of \(cut.joined(separator: ", ")) was read, so there are fewer lines than asked for.")
        }
        let running = record.map { kill(pid_t($0.pid), 0) == 0 }
        return AppLogs(bundle: bundle, pid: record?.pid, launched: record?.launched, running: running,
                       stdout: stdout.lines, stderr: stderr.lines,
                       // Drop the date, keep the time.
                       oslog: oslog.lines.map { $0.count > 11 ? String($0.dropFirst(11)) : $0 },
                       note: notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    /// The most of any one log that is searched for the lines asked for.
    static let logWindow = 1 << 20

    /// The last `count` lines of a file, reading at most `window` bytes from its end.
    static func tail(_ path: String?, count: Int, window: Int = logWindow) -> (lines: [String], cut: Bool) {
        guard let path, let file = FileHandle(forReadingAtPath: path) else { return ([], false) }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return ([], false) }
        let start = size > UInt64(window) ? size - UInt64(window) : 0
        guard (try? file.seek(toOffset: start)) != nil,
              let data = try? file.read(upToCount: window) else { return ([], false) }
        return lastLines(data, more: start > 0, count: count) { _ in true }
    }

    /// The last `count` non-empty lines that `keep` accepts, leaving out runtime noise and
    /// scanning back from the end. `more` says the log goes on before `data`, whose first line
    /// may then be partial: it is dropped, unless it is all there is. `cut` says lines are missing for it.
    static func lastLines(_ data: Data, more: Bool, count: Int,
                          where keep: (String) -> Bool) -> (lines: [String], cut: Bool) {
        var lines: [String] = []
        var end = data.endIndex
        while end > data.startIndex, lines.count < count {
            let newline = data[data.startIndex..<end].lastIndex(of: 10)
            let start = newline.map { $0 + 1 } ?? data.startIndex
            if newline == nil && more {
                return ((lines.isEmpty ? ["…" + String(decoding: data[start..<end], as: UTF8.self)] : lines.reversed()), true)
            }
            if start < end {
                let line = String(decoding: data[start..<end], as: UTF8.self)
                if keep(line), !runtimeNoise.contains(where: { line.contains($0) }) { lines.append(line) }
            }
            end = newline ?? data.startIndex
        }
        return (lines.reversed(), more && lines.count < count)
    }

    /// Lines every simulator app prints to stderr at launch.
    static let runtimeNoise = ["IOSurfaceClientSetSurfaceNotify failed", "is implemented in both",
                               "One of the duplicates must be removed", "BUG in libdispatch"]

    /// The newest crash report from this device, optionally for one app or pid.
    public func latestCrash(bundle: String? = nil, pid: Int? = nil, after: Date? = nil,
                            reports: URL = FileManager.default.homeDirectoryForCurrentUser
                                .appendingPathComponent("Library/Logs/DiagnosticReports")) throws -> CrashReport? {
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let recent = files.filter { $0.pathExtension == "ips" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .filter { $0.1 > (after ?? Date(timeIntervalSinceNow: -7 * 86400)) }
            .sorted { $0.1 > $1.1 }
        for (file, _) in recent {
            guard let report = try? CrashReport(ips: Data(contentsOf: file), path: file.path, udid: udid) else { continue }
            if let bundle, report.bundle != bundle { continue }
            if let pid, report.pid != pid { continue }
            return report
        }
        return nil
    }
}

extension CrashReport {
    /// Parses a `.ips` file (a JSON header line, then the JSON report) if it is from `udid`.
    init?(ips data: Data, path: String, udid: String) throws {
        let text = String(decoding: data, as: UTF8.self)
        guard let split = text.firstIndex(of: "\n") else { return nil }
        let header = try JSONSerialization.jsonObject(with: Data(text[..<split].utf8)) as? [String: Any] ?? [:]
        guard let body = try JSONSerialization.jsonObject(with: Data(text[text.index(after: split)...].utf8)) as? [String: Any],
              (body["coalitionName"] as? String)?.hasSuffix(udid) == true else { return nil }
        let exception = body["exception"] as? [String: Any] ?? [:]
        var summary = [exception["type"], exception["signal"]].compactMap { $0 as? String }
        if summary.count == 2 { summary = ["\(summary[0]) (\(summary[1]))"] }
        if let subtype = exception["subtype"] as? String { summary.append(subtype) }
        let termination = (body["termination"] as? [String: Any]).flatMap { t -> String? in
            let parts = [t["namespace"], t["indicator"]].compactMap { $0 as? String }
            let by = (t["byProc"] as? String).map { " by \($0)" } ?? ""
            return parts.isEmpty ? nil : parts.joined(separator: " ") + by
        }
        // Fatal errors and assertion messages: "asi" maps an image to its messages.
        let asi = (body["asi"] as? [String: Any])?.values.compactMap { $0 as? [String] }.joined().joined(separator: " ")
        let reason = (body["exceptionReason"] as? [String: Any])?["composed_message"] as? String
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        let faulting = body["faultingThread"] as? Int ?? 0
        // An uncaught exception's own backtrace says more than the abort it ends in.
        let last = body["lastExceptionBacktrace"] as? [[String: Any]]
        let rawFrames = last ?? (faulting < threads.count ? threads[faulting]["frames"] as? [[String: Any]] : nil) ?? []
        let frames = rawFrames.prefix(15).enumerated().map { index, frame -> String in
            let image = (frame["imageIndex"] as? Int).flatMap { $0 < images.count ? images[$0] : nil }
            let imagePath = image?["path"] as? String ?? ""
            let name = image?["name"] as? String ?? URL(fileURLWithPath: imagePath).lastPathComponent
            var line = "\(index)".padding(toLength: 3, withPad: " ", startingAt: 0) + name
            if let symbol = frame["symbol"] as? String {
                line += "  \(symbol)" + ((frame["symbolLocation"] as? Int).map { " + \($0)" } ?? "")
            } else if let offset = frame["imageOffset"] as? Int {
                line += " + \(offset)"
            }
            if let file = frame["sourceFile"] as? String {
                line += "  (\(file)" + ((frame["sourceLine"] as? Int).map { ":\($0)" } ?? "") + ")"
            }
            return (imagePath.contains(".app/") ? "› " : "  ") + line
        }
        let threadName = last != nil ? "Exception backtrace"
            : "Crashed thread \(faulting)" + ((faulting < threads.count ? threads[faulting]["queue"] as? String : nil).map { " (\($0))" } ?? "")
        self.init(path: path, process: body["procName"] as? String ?? header["name"] as? String ?? "?",
                  bundle: header["bundleID"] as? String, pid: body["pid"] as? Int ?? 0,
                  time: header["timestamp"] as? String ?? "?", exception: summary.joined(separator: ", "),
                  termination: termination, message: [reason, asi].compactMap { $0 }.first { !$0.isEmpty },
                  thread: threadName, frames: frames)
    }
}
