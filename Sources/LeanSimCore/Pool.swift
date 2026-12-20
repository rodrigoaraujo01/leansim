import Darwin
import Foundation

/// Lean devices handed to agents.
///
/// A **template** is a lean device primed once and kept shut down. A **slot** is a
/// device made from it that keeps its UDID for life: launchd_sim's overrides are
/// keyed by UDID outside the device's files, so a slot is stripped once (its first
/// boot is stock; `boot()` restores the overrides and reboots) and stays lean.
/// Acquiring an idle slot swaps its data directory for an APFS clone of the
/// template's (`clonefile`, under a second for 4 GB) and boots it lean in ~20 s.
/// Releasing shuts it down, resets its data and boots it once so the data's
/// first-boot migration is out of the way before the next acquire.
///
/// The registry is one JSON file under an exclusive lock, held for the whole of an
/// acquire or release so boots never overlap on a RAM-starved Mac.
public struct Pool: Codable, Sendable {
    public struct Template: Codable, Sendable, Equatable {
        public let udid, name, model, runtime: String
        public let profile: String
        public let tier: Tier
        public let enable: [String]
        public let created: Date
    }

    public struct Slot: Codable, Sendable, Equatable {
        public let udid, name, template: String
        public var owner: String?
        public var acquired: Date?
        /// A random token handed to whoever acquired the slot. Over MCP, releasing the slot
        /// or running a destructive tool on it requires this token, so one agent cannot
        /// discard another agent's device by mistake.
        public var lease: String?
        /// Reset from the template and booted once since its last session, so its next
        /// boot is lean. Data copied to another UDID carries absolute paths, and its
        /// first boot migrates them (datamigrator, installd, appstored… stay resident).
        public var ready: Bool?
    }

    public var templates: [Template] = []
    public var slots: [Slot] = []
    /// Other devices leansim created (leansim create and clone, MCP create_lean_device
    /// and clone) or that the user adopted. With templates and slots, these are the only
    /// devices the MCP server acts on unless it runs with --allow-any-device.
    public var managed: [String]?

    public init() {}

    public func isManaged(_ udid: String) -> Bool {
        let id = udid.uppercased()
        return managed?.contains(id) == true || templates.contains { $0.udid == id } || slots.contains { $0.udid == id }
    }

    /// The template for a model, runtime and set of enabled categories.
    public func template(model: String, runtime: String, enable: [String]) -> Template? {
        templates.first { $0.model == model && $0.runtime == runtime && Set($0.enable) == Set(enable) }
    }

    /// Owner of a slot that a detached `pool settle` is resetting.
    static let settler = "leansim-settle"

    /// An unowned slot of `template` that `isShutdown` confirms is shut down, ready ones first.
    func idleSlot(of template: String, isShutdown: (String) -> Bool) -> Slot? {
        let idle = slots.filter { $0.template == template && $0.owner == nil && isShutdown($0.udid) }
        return idle.first { $0.ready == true } ?? idle.first
    }

    /// Drops entries whose device no longer exists. A slot outlives its template
    /// so that it can still be found and released (which then deletes it).
    mutating func prune(existing: Set<String>) {
        templates.removeAll { !existing.contains($0.udid) }
        slots.removeAll { !existing.contains($0.udid) }
        managed?.removeAll { !existing.contains($0) }
    }

    static func runtimeSuffix(_ runtime: String) -> String {
        runtime.split(separator: ".").last.map(String.init) ?? runtime
    }

    static func templateName(model: String, runtime: String, enable: [String]) -> String {
        let features = enable.isEmpty ? "lean" : enable.sorted().joined(separator: "+")
        return "leansim-template \(model) \(runtimeSuffix(runtime)) \(features)"
    }
}

/// Free memory as the kernel reports it to `memory_pressure`: percent available.
public enum HostMemory {
    public static func availablePercent() -> Int {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0 else { return 100 }
        return Int(level)
    }
}

public struct Session: Codable, Sendable {
    public let udid, name, template: String
    public let owner: String?
    public let acquired: Date?
    public let state: String
    /// Seconds the acquire took; nil when listing.
    public var seconds: Double?
    /// True when the slot was created by this acquire (its first boot is stock, then a reboot).
    public var created: Bool?
    public var footprintBytes: UInt64?
    public var processCount: Int?
    /// Only in the result of an acquire: pass it to release (and destructive MCP tools).
    public var lease: String?

    public var summary: String {
        var parts = ["\(name)  \(udid)  \(state)", owner.map { "owner \($0)" } ?? "idle"]
        if let footprintBytes, let processCount {
            parts.append(String(format: "%.0f MB, %d processes", Double(footprintBytes) / 1_048_576, processCount))
        }
        if let seconds { parts.append(String(format: "%.0f s%@", seconds, created == true ? " (new slot)" : "")) }
        return parts.joined(separator: "  ")
    }
}

public struct PoolStore: Sendable {
    public let directory: URL

    public init(directory: URL? = nil) {
        let env = ProcessInfo.processInfo.environment["LEANSIM_STATE_DIR"]
        self.directory = directory ?? env.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/leansim")
    }

    var file: URL { directory.appendingPathComponent("pool.json") }

    /// Runs `body` on the registry under an exclusive lock and saves what it leaves.
    /// The lock is on a separate, stable file because the registry is replaced atomically.
    public func update<R>(_ body: (inout Pool) throws -> R) throws -> R {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = open(directory.appendingPathComponent("pool.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var pool = FileManager.default.fileExists(atPath: file.path)
            ? try JSONDecoder.pool.decode(Pool.self, from: Data(contentsOf: file)) : Pool()
        let before = pool
        // Save even when body throws, so a slot created before a failure is not lost.
        do {
            let result = try body(&pool)
            if pool != before { try save(pool) }
            return result
        } catch {
            if pool != before { try? save(pool) }
            throw error
        }
    }

    /// The registry as it is now, without waiting for the lock (it is replaced atomically).
    public func read() throws -> Pool {
        guard FileManager.default.fileExists(atPath: file.path) else { return Pool() }
        return try JSONDecoder.pool.decode(Pool.self, from: Data(contentsOf: file))
    }

    /// Records a device as created by leansim, so the MCP server may act on it.
    public func markManaged(_ udid: String) throws {
        let id = udid.uppercased()
        try update { pool in
            if !pool.isManaged(id) { pool.managed = (pool.managed ?? []) + [id] }
        }
    }

    /// Starts `executable pool settle` detached, logging to settle.log in the state directory.
    public func spawnSettle(executable: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("settle.log")
        if !FileManager.default.fileExists(atPath: log.path) { try Data().write(to: log) }
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["pool", "settle"]
        var env = ProcessInfo.processInfo.environment
        env["LEANSIM_STATE_DIR"] = directory.path
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
    }

    private func save(_ pool: Pool) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(pool).write(to: file, options: .atomic)
    }
}

extension Pool: Equatable {}

extension JSONDecoder {
    static var pool: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension Simulator {
    /// Replaces the device's data directory with an APFS clone of `source`'s. Both must be shut down.
    func resetData(from source: Simulator) throws {
        try replaceDirectory(dataDirectory, withCloneOf: source.dataDirectory)
    }
}

extension Simulator {
    /// Resets the data from `template`, then boots and shuts down once (~20 s).
    func settle(from template: Simulator) throws {
        try resetData(from: template)
        do {
            try boot()
            try shutdown()
        } catch {
            try? shutdown()
            throw error
        }
    }
}

public struct PoolOptions: Sendable {
    /// Refuse to boot an idle slot below this much free memory, in percent.
    public var minFreePercent = 20
    /// A new slot's first boot is stock (~9.7 GB footprint, briefly): ask for more room.
    public var minFreePercentNewSlot = 50
    public init() {}
}

extension Xcode {
    /// Creates a lean template: create, boot, apply, clear widgets (unless enabled),
    /// boot lean and let first-run work settle for `prime` seconds, then shut down.
    public func createTemplate(model: String, runtime: String, profile path: String, tier: Tier = .aggressive,
                               enable: [String] = [], prime: Double = 300, store: PoolStore = PoolStore(),
                               progress: (String) -> Void = { _ in }) throws -> Pool.Template {
        let profilePath = URL(fileURLWithPath: path).standardizedFileURL.path
        let profile = try Profile(path: profilePath)
        guard profile.runtime == runtime else {
            throw LeanSimError.invalid("Profile is for \(profile.runtime), not \(runtime).")
        }
        _ = try profile.enabledLabels(Set(enable))
        // Priming takes minutes: hold the registry lock only to check and to record.
        try store.update { pool in
            pool.prune(existing: Set(try listDevices().map(\.udid)))
            if let existing = pool.template(model: model, runtime: runtime, enable: enable) {
                throw LeanSimError.invalid("Template \(existing.name) (\(existing.udid)) exists. Delete it to rebuild.")
            }
        }
        let name = Pool.templateName(model: model, runtime: runtime, enable: enable)
        progress("Creating \(name)")
        let id = try create(name: name, model: model, runtime: runtime)
        let sim = Simulator(xcode: self, udid: id)
        do {
            try sim.boot()
            progress("Applying \(profilePath)")
            _ = try sim.apply(profile, tier: tier, enable: enable)
            try sim.shutdown()
            if !enable.contains("widgets") { _ = try sim.removeHomeScreenWidgets() }
            try sim.boot()
            progress("Priming for \(Int(prime)) s")
            Thread.sleep(forTimeInterval: prime)
            let cores = try sim.cpuCores(over: 10)
            progress(String(format: "Settled at %.2f cores", cores))
            guard cores < 0.5 else {
                throw LeanSimError.invalid(String(format: "Template still busy after priming (%.2f cores). Prime longer.", cores))
            }
            try sim.shutdown()
            let template = Pool.Template(udid: id, name: name, model: model, runtime: runtime, profile: profilePath,
                                         tier: tier, enable: enable.sorted(), created: Date())
            try store.update { pool in
                if let existing = pool.template(model: model, runtime: runtime, enable: enable) {
                    throw LeanSimError.invalid("Template \(existing.name) was created meanwhile; discarding this one.")
                }
                pool.templates.append(template)
            }
            return template
        } catch {
            try? sim.shutdown()
            try? sim.delete()
            throw error
        }
    }

    /// Boots a lean device for `owner`: an idle slot reset from the template, or a new slot.
    public func acquire(model: String, runtime: String, enable: [String] = [], owner: String,
                        options: PoolOptions = PoolOptions(), store: PoolStore = PoolStore(),
                        reuseIdle: Bool = true) throws -> Session {
        let start = ProcessInfo.processInfo.systemUptime
        return try store.update { pool in
            let devices = try listDevices()
            pool.prune(existing: Set(devices.map(\.udid)))
            guard let template = pool.template(model: model, runtime: runtime, enable: enable) else {
                let flags = enable.map { " --enable \($0)" }.joined()
                throw LeanSimError.invalid("No template for \(model) on \(runtime) with [\(enable.sorted().joined(separator: ", "))]. "
                    + "Create one: leansim template create --model \"\(model)\" --runtime \(runtime) --profile <path>\(flags)")
            }
            let states = Dictionary(uniqueKeysWithValues: devices.map { ($0.udid, $0.state) })
            let free = HostMemory.availablePercent()
            var slot: Pool.Slot
            let created: Bool
            if reuseIdle, let idle = pool.idleSlot(of: template.udid, isShutdown: { states[$0] == "Shutdown" }) {
                guard free >= options.minFreePercent else {
                    throw LeanSimError.invalid("Only \(free)% of memory is free (need \(options.minFreePercent)%). Release a device first.")
                }
                slot = idle
                created = false
                // A slot whose release was interrupted may hold an old session's data.
                if slot.ready != true {
                    try Simulator(xcode: self, udid: slot.udid).settle(from: Simulator(xcode: self, udid: template.udid))
                }
            } else {
                guard free >= options.minFreePercentNewSlot else {
                    throw LeanSimError.invalid("Only \(free)% of memory is free; a new slot's first (stock) boot needs "
                        + "\(options.minFreePercentNewSlot)%. Release a device, or run leansim pool prewarm when the Mac is idle.")
                }
                let number = (pool.slots.filter { $0.template == template.udid }.count) + 1
                let name = "leansim-slot \(template.model) \(Pool.runtimeSuffix(runtime)) #\(number)-\(UUID().uuidString.prefix(4))"
                let id = try Simulator(xcode: self, udid: template.udid).clone(name: name)
                slot = Pool.Slot(udid: id, name: name, template: template.udid)
                pool.slots.append(slot)
                created = true
            }
            let sim = Simulator(xcode: self, udid: slot.udid)
            do { try sim.boot() } catch { try? sim.shutdown(); throw error }
            slot.owner = owner
            slot.acquired = Date()
            slot.ready = false
            slot.lease = UUID().uuidString
            if let index = pool.slots.firstIndex(where: { $0.udid == slot.udid }) { pool.slots[index] = slot }
            var session = Session(udid: slot.udid, name: slot.name, template: template.name, owner: owner,
                                  acquired: slot.acquired, state: "Booted")
            session.seconds = ProcessInfo.processInfo.systemUptime - start
            session.created = created
            session.lease = slot.lease
            return session
        }
    }

    /// Creates idle slots ahead of time, one at a time, so acquires skip the stock first boot.
    public func prewarm(model: String, runtime: String, enable: [String] = [], count: Int,
                        options: PoolOptions = PoolOptions(), store: PoolStore = PoolStore(),
                        progress: (String) -> Void = { _ in }) throws -> [Session] {
        var made: [Session] = []
        while true {
            let idle = try store.update { pool in
                pool.slots.filter { slot in
                    slot.owner == nil && pool.templates.contains {
                        $0.udid == slot.template && $0.model == model && $0.runtime == runtime && Set($0.enable) == Set(enable)
                    }
                }.count
            }
            if idle >= count { return made }
            progress("Creating slot \(idle + 1) of \(count)")
            let session = try acquire(model: model, runtime: runtime, enable: enable, owner: "leansim-prewarm",
                                      options: options, store: store, reuseIdle: false)
            made.append(try release(session.udid, lease: session.lease, store: store))
        }
    }

    /// Shuts the slot down and resets its data from the template, or deletes it.
    /// With `deferSettle`, it returns once the slot is shut down and leaves the reset and
    /// settling boot (~20 s) to `settlePending`, which `PoolStore.spawnSettle` runs detached.
    /// With `lease` (always over MCP), only the holder of that lease can release the slot.
    @discardableResult
    public func release(_ selector: String, lease: String? = nil, delete: Bool = false, deferSettle: Bool = false,
                        store: PoolStore = PoolStore(), checkpoints: CheckpointStore = CheckpointStore()) throws -> Session {
        let device = try listDevices(device: selector)[0]
        return try store.update { pool in
            guard let index = pool.slots.firstIndex(where: { $0.udid == device.udid }) else {
                throw LeanSimError.invalid("\(device.name) is not a pool device.")
            }
            let slot = pool.slots[index]
            if let lease, slot.lease != lease {
                throw LeanSimError.invalid(slot.owner == nil ? "\(slot.name) is not acquired."
                    : "\(slot.name) is held by \(slot.owner ?? "another agent") under a different lease. Only its holder can release it.")
            }
            let sim = Simulator(xcode: self, udid: slot.udid)
            if try sim.state() != "Shutdown" { try sim.shutdown() }
            let orphan = !pool.templates.contains { $0.udid == slot.template }
            // The next owner starts from the template; an old session's checkpoints would only take disk.
            try checkpoints.deleteAll(udid: slot.udid)
            if delete || orphan {
                try sim.delete()
                pool.slots.remove(at: index)
            } else {
                pool.slots[index].owner = nil
                pool.slots[index].acquired = nil
                pool.slots[index].ready = false
                pool.slots[index].lease = nil
                if !deferSettle {
                    try sim.settle(from: Simulator(xcode: self, udid: slot.template))
                    pool.slots[index].ready = true
                }
            }
            let template = pool.templates.first { $0.udid == slot.template }
            return Session(udid: slot.udid, name: slot.name, template: template?.name ?? slot.template,
                           owner: nil, acquired: nil, state: delete || orphan ? "Deleted" : "Shutdown")
        }
    }

    /// Resets and settles every idle slot that is not ready. Returns their UDIDs.
    /// Each slot is claimed under the lock and settled outside it, so acquires of
    /// other slots go ahead meanwhile.
    @discardableResult
    public func settlePending(store: PoolStore = PoolStore()) throws -> [String] {
        let claimed = try store.update { pool -> [Pool.Slot] in
            let states = Dictionary(uniqueKeysWithValues: try listDevices().map { ($0.udid, $0.state) })
            var picked: [Pool.Slot] = []
            for i in pool.slots.indices {
                let slot = pool.slots[i]
                // A settler that died leaves its claim behind; take it over after 10 minutes.
                let stale = slot.owner == Pool.settler && (slot.acquired ?? .distantPast) < Date(timeIntervalSinceNow: -600)
                guard slot.owner == nil || stale, slot.ready != true, states[slot.udid] == "Shutdown",
                      pool.templates.contains(where: { $0.udid == slot.template }) else { continue }
                pool.slots[i].owner = Pool.settler
                pool.slots[i].acquired = Date()
                picked.append(pool.slots[i])
            }
            return picked
        }
        var done: [String] = []
        var failure: Error?
        for slot in claimed {
            var ready = false
            do {
                try Simulator(xcode: self, udid: slot.udid).settle(from: Simulator(xcode: self, udid: slot.template))
                ready = true
                done.append(slot.udid)
            } catch { failure = failure ?? error }
            try store.update { pool in
                guard let i = pool.slots.firstIndex(where: { $0.udid == slot.udid }) else { return }
                pool.slots[i].owner = nil
                pool.slots[i].acquired = nil
                pool.slots[i].ready = ready
            }
        }
        if let failure { throw failure }
        return done
    }

    /// Deletes a template and its idle slots. Slots in use are deleted when released.
    public func deleteTemplate(_ selector: String, store: PoolStore = PoolStore()) throws -> [String] {
        let device = try listDevices(device: selector)[0]
        return try store.update { pool in
            guard pool.templates.contains(where: { $0.udid == device.udid }) else {
                throw LeanSimError.invalid("\(device.name) is not a template.")
            }
            var deleted = [device.udid]
            for slot in pool.slots where slot.template == device.udid && slot.owner == nil {
                let sim = Simulator(xcode: self, udid: slot.udid)
                if try sim.state() != "Shutdown" { try sim.shutdown() }
                try sim.delete()
                deleted.append(slot.udid)
            }
            pool.slots.removeAll { deleted.contains($0.udid) }
            try Simulator(xcode: self, udid: device.udid).delete()
            pool.templates.removeAll { $0.udid == device.udid }
            return deleted
        }
    }

    /// Templates and slots, with memory for booted slots when `measure` is set.
    public func poolStatus(measure: Bool = false, meter: any MemoryMeasuring = FootprintMeter(),
                           store: PoolStore = PoolStore()) throws -> (templates: [Pool.Template], sessions: [Session]) {
        let devices = try listDevices()
        let pool = try store.update { pool -> Pool in
            pool.prune(existing: Set(devices.map(\.udid)))
            return pool
        }
        let states = Dictionary(uniqueKeysWithValues: devices.map { ($0.udid, $0.state) })
        let names = Dictionary(uniqueKeysWithValues: pool.templates.map { ($0.udid, $0.name) })
        let sessions = pool.slots.map { slot -> Session in
            var session = Session(udid: slot.udid, name: slot.name, template: names[slot.template] ?? slot.template,
                                  owner: slot.owner, acquired: slot.acquired, state: states[slot.udid] ?? "Missing")
            if measure, session.state == "Booted", let report = try? meter.measure(udid: slot.udid) {
                session.footprintBytes = report.totalBytes
                session.processCount = report.processCount
            }
            return session
        }
        return (pool.templates, sessions)
    }
}
