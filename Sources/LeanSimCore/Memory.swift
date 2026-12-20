import Foundation

/// What one booted simulator costs: the `phys_footprint` of every process under
/// that device's `launchd_sim`.
///
/// phys_footprint counts dirty memory including compressed and swapped pages, which
/// is what a simulator really costs a RAM-starved Mac. Summing per process slightly
/// over-counts shared pages, but on iOS 27.2 a de-duplicated `footprint` over the
/// whole tree came within 3% of the sum (docs/baseline.md), so the sum is used:
/// it is cheaper and gives a per-process breakdown for free.
public struct MemoryReport: Codable, Sendable {
    public struct Process: Codable, Sendable {
        public let pid: Int32
        public let name: String
        /// Executable path relative to the runtime root, or the full command for host processes.
        public let path: String
        public let bytes: UInt64
        /// Dirty pages in RAM: footprint minus what is compressed or swapped out.
        public let residentBytes: UInt64?
    }
    public let udid: String
    public let processCount: Int
    public let totalBytes: UInt64
    /// Sum of resident dirty memory. On a Mac under memory pressure most of a simulator's
    /// footprint is compressed, so this is what a roomier Mac would show — and the number
    /// to compare with tools that report resident memory.
    public let residentBytes: UInt64?
    /// Largest first.
    public let processes: [Process]

    public init(udid: String, processCount: Int, totalBytes: UInt64, residentBytes: UInt64? = nil, processes: [Process]) {
        self.udid = udid
        self.processCount = processCount
        self.totalBytes = totalBytes
        self.residentBytes = residentBytes
        self.processes = processes
    }

    public var summary: String {
        let mb = { (b: UInt64) in String(format: "%.0f MB", Double(b) / 1_048_576) }
        let top = processes.prefix(15).map { "  \(mb($0.bytes).leftPad(8))  \($0.name)" }
        let resident = residentBytes.map { ", \(mb($0)) resident" } ?? ""
        return (["\(udid): \(processCount) processes, \(mb(totalBytes)) footprint\(resident)"] + top).joined(separator: "\n")
    }
}

public protocol MemoryMeasuring: Sendable {
    func measure(udid: String) throws -> MemoryReport
}

public struct FootprintMeter: MemoryMeasuring {
    let ps = Command(executable: "/bin/ps", environment: [:])
    let footprint = Command(executable: "/usr/bin/footprint", environment: [:])

    public init() {}

    public func measure(udid: String) throws -> MemoryReport {
        let table = try ps.run(["-axo", "pid=,ppid=,command="]).text
        let (pids, commands) = try Self.tree(of: udid, psOutput: table)
        var sizes: [Int32: Sample] = [:]
        // footprint takes many -p at once; batches keep the argument list sane.
        for batch in stride(from: 0, to: pids.count, by: 40).map({ Array(pids[$0..<min($0 + 40, pids.count)]) }) {
            // A process can exit between ps and footprint; footprint then fails for the
            // whole batch, so fall back to one at a time.
            if let out = try? footprint.run(["--swapped"] + batch.flatMap { ["-p", String($0)] }, timeout: 60) {
                sizes.merge(Self.parse(out.text)) { $1 }
            } else {
                for pid in batch {
                    if let out = try? footprint.run(["--swapped", "-p", String(pid)], timeout: 30) {
                        sizes.merge(Self.parse(out.text)) { $1 }
                    }
                }
            }
        }
        let rows = sizes.map { pid, value in
            MemoryReport.Process(pid: pid, name: value.name, path: Self.relativePath(commands[pid] ?? ""),
                                 bytes: value.footprint, residentBytes: value.resident)
        }.sorted { $0.bytes > $1.bytes }
        let resident = rows.allSatisfy { $0.residentBytes != nil } ? rows.reduce(0) { $0 + ($1.residentBytes ?? 0) } : nil
        return MemoryReport(udid: udid, processCount: pids.count, totalBytes: rows.reduce(0) { $0 + $1.bytes },
                            residentBytes: resident, processes: rows)
    }

    /// The device's launchd_sim and all its descendants.
    static func tree(of udid: String, psOutput: String) throws -> ([Int32], [Int32: String]) {
        var children: [Int32: [Int32]] = [:]
        var commands: [Int32: String] = [:]
        var root: Int32?
        for line in psOutput.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            let command = String(parts[2])
            children[ppid, default: []].append(pid)
            commands[pid] = command
            if command.hasPrefix("launchd_sim "), command.contains(udid) { root = pid }
        }
        guard let root else { throw LeanSimError.invalid("\(udid) is not booted (no launchd_sim).") }
        var pids: [Int32] = []
        var stack = [root]
        while let pid = stack.popLast() {
            pids.append(pid)
            stack += children[pid, default: []]
        }
        return (pids, commands)
    }

    struct Sample { let name: String; let footprint: UInt64; let resident: UInt64? }

    /// Per process: the header `name [pid]: … Footprint:`, then with --swapped the first
    /// `TOTAL` row (Dirty, Swapped, …), then `phys_footprint: 168 MB`.
    static func parse(_ text: String) -> [Int32: Sample] {
        var result: [Int32: Sample] = [:]
        var current: (pid: Int32, name: String, resident: UInt64?)?
        func bytes(_ number: Substring, _ unit: Substring) -> UInt64? {
            guard let value = Double(number) else { return nil }
            let scale: Double = switch unit { case "KB": 1024; case "MB": 1_048_576; case "GB": 1_073_741_824; default: 1 }
            return UInt64(value * scale)
        }
        for line in text.split(separator: "\n") {
            if let header = line.firstMatch(of: /^(.+?) \[(\d+)\]: .*Footprint:/), let pid = Int32(header.2) {
                current = (pid, String(header.1), nil)
            } else if current != nil, current?.resident == nil,
                      let total = line.firstMatch(of: /^\s*([\d.]+) (B|KB|MB|GB)\s+([\d.]+) (B|KB|MB|GB)\s+.*TOTAL$/),
                      let dirty = bytes(total.1, total.2), let swapped = bytes(total.3, total.4) {
                current?.resident = dirty > swapped ? dirty - swapped : 0
            } else if let c = current, let value = line.firstMatch(of: /^\s*phys_footprint: ([\d.]+) (B|KB|MB|GB)/),
                      let footprint = bytes(value.1, value.2) {
                result[c.pid] = Sample(name: c.name, footprint: footprint, resident: c.resident)
                current = nil
            }
        }
        return result
    }

    static func relativePath(_ command: String) -> String {
        guard let range = command.range(of: "RuntimeRoot") else { return command }
        let rest = command[range.upperBound...]
        // Arguments start with " -"; paths inside the runtime root have no spaces.
        return String(rest.split(separator: " ", maxSplits: 1).first ?? rest)
    }
}

extension String {
    func leftPad(_ width: Int) -> String { count >= width ? self : String(repeating: " ", count: width - count) + self }
}
