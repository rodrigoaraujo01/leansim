import Darwin
import Foundation

/// A named copy of a device's data directory, taken while it was shut down.
///
/// Checkpoints are `clonefile(2)` copies, sharing file blocks until either copy changes.
/// They belong to one UDID and are restored into that same device: launchd_sim's
/// overrides are keyed by UDID, and the data holds absolute paths with the UDID in them,
/// so the same device boots lean without an extra settling boot. Nothing in memory survives:
/// a restore is a cold boot into the saved files.
public struct Checkpoint: Codable, Sendable, Equatable {
    public let name: String
    public let device: String
    public let created: Date
}

/// What a save or restore did, for the CLI and MCP replies.
public struct CheckpointResult: Codable, Sendable {
    public let checkpoint: Checkpoint
    public let action: String
    /// Whether the device is booted again afterwards.
    public let booted: Bool
    public let seconds: Double

    public var summary: String {
        String(format: "%@ %@ on %@ in %.1f s%@", action, checkpoint.name, checkpoint.device, seconds,
               booted ? ", booted" : ", shut down")
    }
}

/// Checkpoints on disk: `<state dir>/checkpoints/<UDID>/<name>/{data, checkpoint.json}`.
/// The state directory must be on the same APFS volume as CoreSimulator's devices.
public struct CheckpointStore: Sendable {
    public let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory ?? PoolStore().directory.appendingPathComponent("checkpoints")
    }

    static let namePattern = "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"

    public static func validate(name: String) throws {
        guard name.range(of: namePattern, options: .regularExpression) == name.startIndex..<name.endIndex else {
            throw LeanSimError.invalid("Checkpoint names are 1–64 letters, digits, '.', '_' or '-', starting with a letter or digit.")
        }
    }

    private func validateDevice(_ udid: String) throws {
        guard !udid.isEmpty, udid.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw LeanSimError.invalid("Invalid checkpoint device identifier.")
        }
    }

    private func folder(_ udid: String) -> URL { directory.appendingPathComponent(udid) }
    private func folder(_ udid: String, _ name: String) -> URL { folder(udid).appendingPathComponent(name) }

    func checkDestination(udid: String, name: String, replace: Bool) throws {
        try validateDevice(udid)
        try Self.validate(name: name)
        if !replace && FileManager.default.fileExists(atPath: folder(udid, name).path) {
            throw LeanSimError.invalid("Checkpoint \(name) exists on \(udid). Delete it, or pass replace.")
        }
    }

    /// Clones `data` into a checkpoint, replacing one of the same name only when `replace` is set.
    public func save(udid: String, name: String, data: URL, replace: Bool = false, now: Date = Date()) throws -> Checkpoint {
        try checkDestination(udid: udid, name: name, replace: replace)
        let manager = FileManager.default
        let target = folder(udid, name)
        try manager.createDirectory(at: folder(udid), withIntermediateDirectories: true)
        let staging = folder(udid).appendingPathComponent(".\(UUID().uuidString)")
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            try cloneTree(data, to: staging.appendingPathComponent("data"))
            let checkpoint = Checkpoint(name: name, device: udid, created: now)
            try JSONEncoder.checkpoint.encode(checkpoint).write(to: staging.appendingPathComponent("checkpoint.json"))
            if replace && manager.fileExists(atPath: target.path) {
                try swapDirectories(staging, target)
                try manager.removeItem(at: staging)
            } else {
                try manager.moveItem(at: staging, to: target)
            }
            return checkpoint
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }

    /// The checkpoint's metadata and its data directory.
    public func find(udid: String, name: String) throws -> (Checkpoint, URL) {
        try validateDevice(udid)
        try Self.validate(name: name)
        let folder = folder(udid, name)
        guard let json = try? Data(contentsOf: folder.appendingPathComponent("checkpoint.json")),
              let checkpoint = try? JSONDecoder.pool.decode(Checkpoint.self, from: json),
              checkpoint.device == udid, checkpoint.name == name else {
            let known = (try? list(udid: udid).map(\.name)) ?? []
            throw LeanSimError.invalid("No checkpoint \(name) on \(udid)."
                + (known.isEmpty ? "" : " Have: \(known.joined(separator: ", "))."))
        }
        return (checkpoint, folder.appendingPathComponent("data"))
    }

    /// Checkpoints of one device, oldest first.
    public func list(udid: String) throws -> [Checkpoint] {
        try validateDevice(udid)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder(udid).path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.compactMap { name in
            (try? Data(contentsOf: folder(udid, name).appendingPathComponent("checkpoint.json")))
                .flatMap { try? JSONDecoder.pool.decode(Checkpoint.self, from: $0) }
        }.sorted { ($0.created, $0.name) < ($1.created, $1.name) }
    }

    /// UDIDs that have a checkpoint folder.
    public func devices() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    public func delete(udid: String, name: String) throws {
        _ = try find(udid: udid, name: name)
        try FileManager.default.removeItem(at: folder(udid, name))
    }

    /// Removes every checkpoint of a device. Returns their names.
    @discardableResult
    public func deleteAll(udid: String) throws -> [String] {
        let names = try list(udid: udid).map(\.name)
        if FileManager.default.fileExists(atPath: folder(udid).path) { try FileManager.default.removeItem(at: folder(udid)) }
        return names
    }
}

/// An APFS clone of the directory tree at `source` (it must not exist at `target`).
func cloneTree(_ source: URL, to target: URL) throws {
    guard clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
        let reason = String(cString: strerror(errno))
        let hint = errno == EXDEV ? " The state directory must be on the same APFS volume as ~/Library/Developer." : ""
        throw LeanSimError.invalid("clonefile \(source.path) → \(target.path) failed: \(reason).\(hint)")
    }
}

/// Replaces the directory at `target` with an APFS clone of `source`.
/// APFS exchanges the trees atomically, keeping the live path valid throughout.
func replaceDirectory(_ target: URL, withCloneOf source: URL) throws {
    let fresh = target.deletingLastPathComponent().appendingPathComponent(".leansim-\(UUID().uuidString)")
    try cloneTree(source, to: fresh)
    do { try swapDirectories(fresh, target) }
    catch { try? FileManager.default.removeItem(at: fresh); throw error }
    try FileManager.default.removeItem(at: fresh)
}

private func swapDirectories(_ a: URL, _ b: URL) throws {
    guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

extension Simulator {
    /// Saves the device's data as `name`. A booted device is shut down for the copy and
    /// booted again unless `boot` is false.
    public func checkpoint(_ name: String, replace: Bool = false, boot: Bool? = nil,
                           store: CheckpointStore = CheckpointStore()) throws -> CheckpointResult {
        try store.checkDestination(udid: udid, name: name, replace: replace)
        let start = ProcessInfo.processInfo.systemUptime
        let wasBooted = try shutDownForCopy()
        let checkpoint = try store.save(udid: udid, name: name, data: dataDirectory, replace: replace)
        let bootAfter = boot ?? wasBooted
        if bootAfter { try self.boot() }
        return CheckpointResult(checkpoint: checkpoint, action: "saved", booted: bootAfter,
                                seconds: ProcessInfo.processInfo.systemUptime - start)
    }

    /// Replaces the device's data with checkpoint `name` and boots it (unless `boot` is false).
    public func restore(_ name: String, boot: Bool = true,
                        store: CheckpointStore = CheckpointStore()) throws -> CheckpointResult {
        let start = ProcessInfo.processInfo.systemUptime
        let (checkpoint, data) = try store.find(udid: udid, name: name)
        _ = try shutDownForCopy()
        try replaceDirectory(dataDirectory, withCloneOf: data)
        if boot { try self.boot() }
        return CheckpointResult(checkpoint: checkpoint, action: "restored", booted: boot,
                                seconds: ProcessInfo.processInfo.systemUptime - start)
    }

    /// Shuts the device down if it is not already. Returns whether it was booted.
    private func shutDownForCopy() throws -> Bool {
        switch try state() {
        case "Shutdown": return false
        case "Booted": try shutdown(); return true
        case let other:
            throw LeanSimError.invalid("Device is \(other); wait until it is booted or shut down.")
        }
    }
}

extension JSONEncoder {
    static var checkpoint: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
