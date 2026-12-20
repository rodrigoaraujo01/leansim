import Darwin
import Foundation

/// Depth-first order is intentional. Test each batch *with* everything
/// accepted so far, so even failures caused by pairs are reproducible.
struct Bisect: Codable {
    struct Failure: Codable, Equatable {
        let check, reason: String
    }

    private(set) var accepted = [String]()
    private(set) var rejected = [String: Failure]()
    private(set) var pending: [[String]]
    /// Candidates the stock device has no service for. Optional so older checkpoints decode.
    private(set) var absent: [String]?

    init(_ candidates: [String]) { pending = candidates.isEmpty ? [] : [candidates] }

    /// Take labels that do not exist out of the search instead of bisecting down to them.
    mutating func drop(_ labels: Set<String>) {
        guard !labels.isEmpty else { return }
        pending = pending.map { $0.filter { !labels.contains($0) } }.filter { !$0.isEmpty }
        absent = ((absent ?? []) + labels).sorted()
    }

    var next: [String]? { pending.last.map { accepted + $0 } }

    mutating func record(_ failure: Failure?) {
        let batch = pending.removeLast()
        if let failure {
            if batch.count == 1 {
                rejected[batch[0]] = failure
            } else {
                let middle = batch.count / 2
                pending.append(Array(batch[middle...]))
                pending.append(Array(batch[..<middle]))
            }
        } else {
            accepted += batch
        }
    }
}

public struct TrimSearch: Codable {
    struct Trial: Codable {
        let labels: [String]
        let smoke: SmokeReport
        let failure: Bisect.Failure?
        let bytes: UInt64?
        let processCount: Int?
        let seconds: Double
    }

    let base: String
    let runtime: String
    let candidates: [String]
    let app: String?
    private var search: Bisect
    private var memoryBeforeBytes: UInt64?
    private var memoryAfterBytes: UInt64?
    private var activeClone: String?
    private var trials = [Trial]()

    public var summary: String {
        let rejected = search.rejected.sorted(by: { $0.key < $1.key }).map { "\($0.key) (\($0.value.check))" }
        let before = memoryBeforeBytes ?? 0
        let after = memoryAfterBytes ?? 0
        return "Accepted: \(search.accepted.joined(separator: ", "))\nRejected: \(rejected.joined(separator: ", "))\n"
            + "Memory: \(before / 1048576) → \(after / 1048576) MiB"
    }

    private init(device: Device, candidates: [String], app: String?) {
        base = device.udid
        runtime = device.runtime
        self.candidates = candidates
        self.app = app
        search = Bisect(candidates)
    }

    private func save(to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: file, options: .atomic)
    }

    public static func run(base selector: String, candidates file: URL, out: URL,
                           progress: (String) -> Void) throws -> TrimSearch {
        // Lock a stable inode because the checkpoint itself is replaced atomically.
        // A second invocation must never treat a live trial as an orphan.
        let lock = open(out.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw LeanSimError.invalid("Another search is using \(out.path).")
        }
        let xcode = try Xcode()
        let device = try xcode.listDevices(device: selector)[0]
        guard device.state == "Shutdown" else { throw LeanSimError.invalid("Shut down the primed base first.") }
        let data = try Data(contentsOf: file)
        let source = String(decoding: data, as: UTF8.self)
        let labels = try source.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[")
            ? JSONDecoder().decode([String].self, from: data)
            : source.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        try Profile.validate(labels)
        guard !labels.isEmpty, Set(labels).count == labels.count else {
            throw LeanSimError.invalid("Expected a nonempty list of distinct candidate labels.")
        }
        let app = ProcessInfo.processInfo.environment["LEANSIM_SMOKE_APP"]
        var state = TrimSearch(device: device, candidates: labels, app: app)
        if FileManager.default.fileExists(atPath: out.path) {
            state = try JSONDecoder().decode(Self.self, from: Data(contentsOf: out))
            guard state.base == device.udid, state.runtime == device.runtime, state.candidates == labels,
                  state.app == app else { throw LeanSimError.invalid("Checkpoint base, candidates or app differ.") }
        }
        try state.run(xcode: xcode, out: out, progress: progress)
        return state
    }

    private mutating func run(xcode: Xcode, out: URL, progress: (String) -> Void) throws {
        let source = Simulator(xcode: xcode, udid: base)
        try cleanInterruptedTrial(xcode, out: out)
        while let labels = trials.isEmpty ? [] : search.next {
            let start = ProcessInfo.processInfo.systemUptime
            let name = "leansim-test-trim-\(UUID())"
            activeClone = name
            try save(to: out)
            progress("Trial \(trials.count + 1): \(labels.isEmpty ? "stock" : labels.joined(separator: ", "))")
            let clone: Simulator
            do { clone = Simulator(xcode: xcode, udid: try source.clone(name: name)) }
            catch {
                try cleanInterruptedTrial(xcode, out: out)
                throw error
            }
            let result = Result { try evaluate(clone, labels: labels, progress: progress) }
            Self.remove(clone)
            activeClone = nil
            if case .failure = result { try save(to: out) }
            let (smoke, failure, memory, loaded) = try result.get()
            let seconds = ProcessInfo.processInfo.systemUptime - start
            progress(String(format: "%.1fs, ", seconds) + (failure.map { "\($0.check): \($0.reason)" }
                ?? "\((memory?.totalBytes ?? 0) / 1048576) MiB"))
            // The stock control is the reference: if it is merely busy at idle,
            // record that and carry on; anything else means the base is broken.
            if labels.isEmpty, let failure, failure.check != "quiet" {
                try save(to: out)
                throw LeanSimError.invalid("Stock smoke failed at \(failure.check): \(failure.reason). Retry to resume.")
            }
            if labels.isEmpty {
                memoryBeforeBytes = memory?.totalBytes
                let missing = Set(candidates).subtracting(loaded)
                if !missing.isEmpty { progress("Not services on this runtime, skipped: \(missing.sorted().joined(separator: ", "))") }
                search.drop(missing)
            }
            if failure == nil { memoryAfterBytes = memory?.totalBytes }
            trials.append(Trial(labels: labels, smoke: smoke, failure: failure, bytes: memory?.totalBytes,
                                processCount: memory?.processCount, seconds: seconds))
            if !labels.isEmpty { search.record(failure) }
            try save(to: out)
        }
    }

    private mutating func cleanInterruptedTrial(_ xcode: Xcode, out: URL) throws {
        if let activeClone {
            // The name was reserved before cloning, even if the process died
            // before simctl returned the UDID.
            let matches = try xcode.listDevices().filter { $0.name == activeClone }
            guard activeClone.hasPrefix("leansim-test-trim-"),
                  UUID(uuidString: String(activeClone.dropFirst("leansim-test-trim-".count))) != nil,
                  matches.count <= 1 else { throw LeanSimError.invalid("Invalid interrupted clone: \(activeClone)") }
            if let clone = matches.first {
                guard clone.udid != base, clone.runtime == runtime else { throw LeanSimError.invalid("Wrong clone.") }
                Self.remove(Simulator(xcode: xcode, udid: clone.udid))
            }
            self.activeClone = nil
            try save(to: out)
        }
    }

    /// simctl delete sometimes fails transiently ("Bad file descriptor") right after a
    /// shutdown; one such failure ended a two-hour search, so retry before giving up.
    private static func remove(_ clone: Simulator) {
        try? clone.shutdown()
        var lastError: Error?
        for attempt in 0..<4 {
            do { return try clone.delete() } catch {
                lastError = error
                Thread.sleep(forTimeInterval: Double(attempt + 1) * 2)
            }
        }
        // CoreSimulator sometimes refuses with "Bad file descriptor" for a while; a stray
        // clone is cheaper than losing hours of search, so log it and go on.
        FileHandle.standardError.write(Data("Could not delete \(clone.udid): \(lastError!.localizedDescription). Delete it later.\n".utf8))
    }

    private func evaluate(_ clone: Simulator, labels: [String], progress: (String) -> Void) throws
        -> (SmokeReport, Bisect.Failure?, MemoryReport?, Set<String>) {
        try clone.boot()
        let axe = try AXe(simulator: clone)
        _ = try clone.prepareEnglish()
        _ = try clone.apply(Profile(runtime: runtime, candidates: labels))
        try clone.shutdown()
        // Measure idle, before smoke opens Settings and Safari: the same window as
        // docs/baseline.md (90 s after boot), so trials compare with the baseline
        // and with each other. A boot that never settles is left for smoke to report.
        let start = ProcessInfo.processInfo.systemUptime
        // Plain `simctl boot`, not bootstatus: with backboardd disabled bootstatus
        // waits for it forever, and smoke's home check already bounds that case.
        try clone.xcode.simctl(["boot", clone.udid], timeout: 120)
        Thread.sleep(forTimeInterval: 90)
        let idle = try? FootprintMeter().measure(udid: clone.udid)
        let smoke = clone.runSmoke(axe: axe, boot: false, start: start)
        progress(smoke.summary)
        // Stock is the reference, so a busy stock device is recorded, not a failure.
        if let first = smoke.checks.first(where: { !$0.passed && !(labels.isEmpty && $0.name == "quiet") }) {
            return (smoke, .init(check: first.name, reason: first.reason), nil, [])
        }
        let disabled = try Simulator.disabledLabels(clone.launchctl(["print-disabled", "system"]))
        let jobs = try clone.jobs()
        let ineffective = labels.filter { !disabled.contains($0) || jobs[$0].flatMap(Int.init) != nil }
        if !ineffective.isEmpty {
            return (smoke, .init(check: "profile", reason: "Still active: \(ineffective)"), nil, [])
        }
        guard let memory = idle, memory.totalBytes > 0 else {
            throw LeanSimError.invalid("footprint returned no measurements.")
        }
        return (smoke, nil, memory, Set(jobs.keys))
    }
}
