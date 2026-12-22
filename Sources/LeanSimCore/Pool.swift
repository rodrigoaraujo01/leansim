import Darwin
import Foundation

/// Lean devices handed to agents.
///
/// A **template** is a lean device primed once and kept shut down. A **slot** is a
/// device made from it that keeps its UDID for life: launchd_sim's overrides are
/// keyed by UDID outside the device's files, so a slot gets them once (`boot()` writes
/// them before its first boot) and stays lean. A new slot is reset like a used one before
/// it is handed out. Acquiring a ready slot boots it without copying its data.
/// Releasing shuts it down and swaps in the slot's own clean baseline (see `SlotReset`).
/// Without a valid one it resets the data from the template and boots it once, so the data's
/// first-boot migration is out of the way before the next acquire, and saves the baseline.
///
/// Slot transitions reserve a generation under the registry lock. Boots run
/// outside that lock with a separate cross-process capacity limit.
public struct Pool: Codable, Sendable {
    public struct Template: Codable, Sendable, Equatable {
        public let udid, name, model, runtime: String
        public let profile: String
        public let tier: Tier
        public let enable: [String]
        public let created: Date
        /// Superseded templates and their slots remain available for inspection and explicit deletion.
        public var retired: Bool?
        /// The language and region it was made with; nil when it took the Mac's.
        public var locale: String?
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
        /// A worker owns this generation until it commits or drops its file lock.
        public internal(set) var transition: String?
        public internal(set) var cleanup: String?
        /// Set by release: the slot's launchd overrides were still those of its baseline, so
        /// restoring the baseline's data is a complete reset.
        public var overridesVerified: Bool?
        /// Overrides after the slot's very first boot, before anyone used it.
        public var cleanOverrides: ServiceOverrides?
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
        let wanted = Set(enable.map(Self.shortName))
        return templates.first {
            $0.retired != true && $0.model == model && $0.runtime == runtime && Set($0.enable.map(Self.shortName)) == wanted
        }
    }

    /// A service's label without `com.apple.`, as template names show it.
    static func shortName(_ name: String) -> String {
        name.hasPrefix("com.apple.") ? String(name.dropFirst("com.apple.".count)) : name
    }

    /// Why nothing matched: a name no profile knows, or the templates there are.
    func missingTemplate(model: String, runtime: String, enable: [String]) -> LeanSimError {
        let others = templates.filter { $0.retired != true && $0.runtime == runtime }
        var names = enable
        for profile in others.lazy.compactMap({ try? Profile(path: $0.profile) }).prefix(1) {
            do { names = try profile.resolve(enable) } catch { return error as? LeanSimError ?? .invalid(String(describing: error)) }
        }
        let available = others.map { "\($0.model) [\($0.enable.sorted().joined(separator: ", "))]" }
        return .invalid("No template for \(model) on \(runtime) with [\(names.sorted().joined(separator: ", "))]. "
            + "Templates on this runtime: \(available.isEmpty ? "none" : available.joined(separator: "; ")). "
            + "Use one of those, or create this one (~6 minutes): leansim template create --model \"\(model)\" --runtime \(runtime) --profile <path>"
            + names.map { " --enable \($0)" }.joined())
    }

    /// Publish only if the active template has not changed during priming.
    mutating func publish(_ next: Template, replacing old: String?) throws {
        guard template(model: next.model, runtime: next.runtime, enable: next.enable)?.udid == old else {
            throw LeanSimError.invalid("Active template changed while priming. Retry.")
        }
        if let old, let i = templates.firstIndex(where: { $0.udid == old }) {
            templates[i].retired = true
        }
        templates.append(next)
    }

    /// An unowned slot of `template` that `isShutdown` confirms is shut down, ready ones first.
    func idleSlot(of template: String, isShutdown: (String) -> Bool) -> Slot? {
        let idle = slots.filter { $0.template == template && $0.owner == nil && $0.transition == nil && isShutdown($0.udid) }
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
        let features = enable.isEmpty ? "lean" : enable.sorted().map(shortName).joined(separator: "+")
        return "leansim-template \(model) \(runtimeSuffix(runtime)) \(features)"
    }
}

/// Free memory as the kernel reports it to `memory_pressure`: percent available.
public enum HostMemory {
    /// Preserve the integer API for callers. Unknown capacity must never admit new work.
    public static func availablePercent() -> Int { level ?? 0 }
    public static var level: Int? { read("kern.memorystatus_level") }
    public static var pressure: Int? { read("kern.memorystatus_vm_pressure_level") }

    private static func read(_ key: String) -> Int? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(key, &level, &size, nil, 0) == 0 else { return nil }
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
    /// True when the slot was created by this acquire (its first boot migrates the data, then it reboots).
    public var created: Bool?
    public var cleanup: String?
    public var footprintBytes: UInt64?
    public var processCount: Int?
    /// Only in the result of an acquire: pass it to release (and destructive MCP tools).
    public var lease: String?

    public var summary: String {
        var parts = ["\(name)  \(udid)  \(state)", owner.map { "owner \($0)" } ?? "idle"]
        if let footprintBytes, let processCount {
            parts.append(String(format: "%.0f MiB, %d processes", Double(footprintBytes) / 1_048_576, processCount))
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

    func claim(_ udid: String) throws -> FileLock? {
        guard UUID(uuidString: udid) != nil else { throw LeanSimError.invalid("Invalid slot ID.") }
        return try FileLock(trying: directory.appendingPathComponent("slot-\(udid).lock"))
    }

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

public struct PoolOptions: Sendable {
    /// Refuse to boot an idle slot below this much free memory, in percent.
    public var minFreePercent = 20
    /// For a long-lived MCP host only. Keep strict completion for CLI and research.
    public var earlyAccess = false
    /// For a new slot whose first boot may be stock (~9.7 GB footprint, briefly): when the
    /// template's overrides are not in the file launchd reads (see `OverridesFile`).
    public var minFreePercentStockBoot = 50
    public init() {}
}

extension Xcode {
    /// Creates a lean template: create, boot, apply, clear widgets (unless enabled),
    /// boot lean and let first-run work settle for `prime` seconds, then shut down.
    public func createTemplate(model: String, runtime: String, profile path: String, tier: Tier = .aggressive,
                               enable: [String] = [], locale: String? = nil, prime: Double = 300, refresh: Bool = false, store: PoolStore = PoolStore(),
                               progress: (String) -> Void = { _ in }) throws -> Pool.Template {
        let profilePath = URL(fileURLWithPath: path).standardizedFileURL.path
        let profile = try Profile(path: profilePath)
        guard profile.runtime == runtime else {
            throw LeanSimError.invalid("Profile is for \(profile.runtime), not \(runtime).")
        }
        let enable = try profile.resolve(enable)
        let requested = try locale.map(DeviceLocale.init)
        // Priming takes minutes: hold the registry lock only to check and to record.
        let old = try store.update { pool -> Pool.Template? in
            pool.prune(existing: Set(try listDevices().map(\.udid)))
            let existing = pool.template(model: model, runtime: runtime, enable: enable)
            if let existing, !refresh {
                throw LeanSimError.invalid("Template \(existing.name) (\(existing.udid)) exists. Use --refresh to prime a replacement.")
            }
            return existing
        }
        // A refresh keeps the language it was made with.
        let locale = try requested ?? old?.locale.map(DeviceLocale.init)
        let name = Pool.templateName(model: model, runtime: runtime, enable: enable)
            + (old == nil ? "" : " " + String(UUID().uuidString.prefix(8)))
        progress("Creating \(name)")
        let id = try create(name: name, model: model, runtime: runtime)
        let sim = Simulator(xcode: self, udid: id)
        do {
            try sim.boot()
            progress("Applying \(profilePath)")
            _ = try sim.apply(profile, tier: tier, enable: enable)
            try sim.shutdown()
            if !enable.contains("widgets") { _ = try sim.removeHomeScreenWidgets() }
            if let locale { _ = try sim.writeLocale(locale) }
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
                                         tier: tier, enable: enable.sorted(), created: Date(), locale: locale?.tag)
            try store.update { try $0.publish(template, replacing: old?.udid) }
            return template
        } catch {
            try? sim.shutdown()
            try? sim.delete()
            throw error
        }
    }

    /// Boots a lean device for `owner`: an idle slot reset from the template, or a new slot.
    /// `locale` applies to this session only; the slot's next reset brings back the template's.
    public func acquire(model: String, runtime: String, enable: [String] = [], locale: String? = nil, owner: String,
                        options: PoolOptions = PoolOptions(), store: PoolStore = PoolStore(),
                        reuseIdle: Bool = true) throws -> Session {
        let start = ProcessInfo.processInfo.systemUptime
        let locale = try locale.map(DeviceLocale.init)
        let generation = UUID().uuidString
        let (slot, template, created, minimum, lock) = try store.update { pool -> (Pool.Slot, Pool.Template, Bool, Int, FileLock) in
            let devices = try listDevices()
            pool.prune(existing: Set(devices.map(\.udid)))
            guard let template = pool.template(model: model, runtime: runtime, enable: enable) else {
                throw pool.missingTemplate(model: model, runtime: runtime, enable: enable)
            }
            let states = Dictionary(uniqueKeysWithValues: devices.map { ($0.udid, $0.state) })
            try BootAdmission.current().check(minimum: 0)
            let free = HostMemory.availablePercent()
            var slot: Pool.Slot
            let created: Bool
            var minimum = options.minFreePercent
            if reuseIdle, let idle = pool.idleSlot(of: template.udid, isShutdown: { states[$0] == "Shutdown" }) {
                guard free >= options.minFreePercent else {
                    throw LeanSimError.invalid("Only \(free)% of memory is free (need \(options.minFreePercent)%). Release a device first.")
                }
                slot = idle
                created = false
            } else {
                let source = Simulator(xcode: self, udid: template.udid)
                let stock = !source.keepsOverridesInFile()
                if stock { minimum = max(minimum, options.minFreePercentStockBoot) }
                guard free >= minimum else {
                    throw LeanSimError.invalid("Only \(free)% of memory is free; a new slot\(stock ? "'s first (stock) boot" : "") needs "
                        + "\(minimum)%. Release a device, or run leansim pool prewarm when the Mac is idle.")
                }
                if reuseIdle && pool.slots.contains(where: { $0.template == template.udid && $0.transition == "Resetting" }) {
                    throw LeanSimError.invalid("A matching slot is being reset. Retry shortly.")
                }
                let number = (pool.slots.filter { $0.template == template.udid }.count) + 1
                let name = "leansim-slot \(template.model) \(Pool.runtimeSuffix(runtime)) #\(number)-\(UUID().uuidString.prefix(4))"
                let id = try source.clone(name: name)
                slot = Pool.Slot(udid: id, name: name, template: template.udid)
                pool.slots.append(slot)
                created = true
            }
            guard let lock = try store.claim(slot.udid),
                  let i = pool.slots.firstIndex(where: { $0.udid == slot.udid }) else {
                throw LeanSimError.invalid("Slot is busy. Retry shortly.")
            }
            pool.slots[i].transition = "Booting"
            pool.slots[i].lease = generation
            pool.slots[i].ready = false
            return (slot, template, created, minimum, lock)
        }
        defer { lock.unlock() }
        let sim = Simulator(xcode: self, udid: slot.udid)
        do {
            if slot.ready != true {
                var reset = SlotReset(xcode: self, udid: slot.udid, template: template, store: store)
                reset.boot = { try $0.boot(minimum: minimum) }
                try reset.run(verified: slot.overridesVerified, clean: slot.cleanOverrides)
            }
            if let locale { _ = try sim.writeLocale(locale) }
            let permit: FileLock?
            if options.earlyAccess {
                permit = try BootAdmission.permit()
                try BootAdmission.current().check(minimum: minimum)
                try sim.bootAndRepair()
                try AXe(simulator: sim).waitFor(id: "Home screen icons", timeout: 30)
            } else {
                permit = nil
                try sim.boot(minimum: minimum)
            }
            let clean = created ? try sim.serviceOverrides() : slot.cleanOverrides
            let acquired = Date()
            try store.update { pool in
                guard let i = pool.slots.firstIndex(where: { $0.udid == slot.udid && $0.lease == generation }) else {
                    throw LeanSimError.invalid("Boot reservation expired.")
                }
                pool.slots[i].owner = owner
                pool.slots[i].acquired = acquired
                pool.slots[i].transition = nil
                pool.slots[i].overridesVerified = nil
                pool.slots[i].cleanOverrides = clean
                pool.slots[i].cleanup = permit == nil ? nil : "pending"
            }
            var session = Session(udid: slot.udid, name: slot.name, template: template.name, owner: owner,
                                  acquired: acquired, state: "Booted")
            session.seconds = ProcessInfo.processInfo.systemUptime - start
            session.created = created
            session.lease = generation
            if let permit {
                session.cleanup = "pending"
                DispatchQueue.global(qos: .utility).async {
                    defer { permit.unlock() }
                    let status: String
                    do {
                        _ = try sim.cleanLateJobs {
                            try store.read().slots.contains { $0.udid == sim.udid && $0.lease == generation && $0.cleanup == "pending" }
                        }
                        status = "verified"
                    } catch { status = "degraded" }
                    try? store.update { pool in
                        if let i = pool.slots.firstIndex(where: { $0.udid == sim.udid && $0.lease == generation }) {
                            pool.slots[i].cleanup = status
                        }
                    }
                }
            }
            return session
        } catch {
            try? sim.shutdown()
            try? store.update { pool in
                if let i = pool.slots.firstIndex(where: { $0.udid == slot.udid && $0.lease == generation }) {
                    pool.slots[i].transition = nil
                    pool.slots[i].lease = nil
                    pool.slots[i].overridesVerified = nil
                }
            }
            throw error
        }
    }

    /// Creates idle slots ahead of time, one at a time, so acquires skip cloning and the extra first boot.
    public func prewarm(model: String, runtime: String, enable: [String] = [], count: Int,
                        options: PoolOptions = PoolOptions(), store: PoolStore = PoolStore(),
                        progress: (String) -> Void = { _ in }) throws -> [Session] {
        var made: [Session] = []
        while true {
            let shutDown = Set(try listDevices().filter { $0.state == "Shutdown" && $0.isAvailable }.map(\.udid))
            let pool = try store.read()
            let active = pool.template(model: model, runtime: runtime, enable: enable)
            let matching = pool.slots.filter { $0.template == active?.udid && $0.owner == nil }
            let idle = matching.filter { $0.ready == true && shutDown.contains($0.udid) }.count
            if idle >= count { return made }
            // Prefer finishing a pending reset over making a new slot.
            if let dirty = matching.first(where: { $0.ready != true && shutDown.contains($0.udid) }) {
                if try settleOne(dirty.udid, store: store) { continue }
                throw LeanSimError.invalid("A matching slot is busy. Retry prewarm shortly.")
            }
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
        let result = try store.update { pool in
            guard let index = pool.slots.firstIndex(where: { $0.udid == device.udid }) else {
                throw LeanSimError.invalid("\(device.name) is not a pool device.")
            }
            let slot = pool.slots[index]
            guard slot.transition == nil else { throw LeanSimError.invalid("Slot is busy. Retry shortly.") }
            if let lease, slot.lease != lease {
                throw LeanSimError.invalid(slot.owner == nil ? "\(slot.name) is not acquired."
                    : "\(slot.name) is held by \(slot.owner ?? "another agent") under a different lease. Only its holder can release it.")
            }
            let sim = Simulator(xcode: self, udid: slot.udid)
            let template = pool.templates.first { $0.udid == slot.template }
            let orphan = template == nil
            let reset = template.map { SlotReset(xcode: self, udid: slot.udid, template: $0, store: store) }
            let state = try sim.state()
            let verified = !delete && state == "Booted" && reset?.overridesVerified() == true
            if state != "Shutdown" { try sim.shutdown() }
            // The next owner starts from the template; an old session's checkpoints would only take disk.
            try checkpoints.deleteAll(udid: slot.udid)
            try SlotReset.clearSessionFiles(udid: slot.udid, state: store.directory)
            if delete || orphan {
                try sim.delete()
                pool.slots.remove(at: index)
            } else {
                pool.slots[index].owner = nil
                pool.slots[index].acquired = nil
                pool.slots[index].ready = false
                pool.slots[index].lease = nil
                pool.slots[index].overridesVerified = verified
                pool.slots[index].cleanup = nil
            }
            BaselineStore(state: store.directory).prune(keeping: Set(pool.slots.map(\.udid)))
            return Session(udid: slot.udid, name: slot.name, template: template?.name ?? slot.template,
                           owner: nil, acquired: nil, state: delete || orphan ? "Deleted" : "Shutdown")
        }
        if !deferSettle && result.state == "Shutdown" {
            _ = try settleOne(device.udid, store: store)
        }
        return result
    }

    /// Claim only the slot about to be reset. A dead process drops its flock,
    /// allowing recovery without a timeout that could steal a slow live boot.
    private func settleOne(_ id: String, store: PoolStore) throws -> Bool {
        let generation = UUID().uuidString
        let reservation = try store.update { pool -> (Pool.Slot, Pool.Template, FileLock)? in
            guard let i = pool.slots.firstIndex(where: { $0.udid == id }) else { return nil }
            let slot = pool.slots[i]
            guard slot.owner == nil, slot.ready != true,
                  let template = pool.templates.first(where: { $0.udid == slot.template }),
                  let lock = try store.claim(id) else { return nil }
            let state = try Simulator(xcode: self, udid: id).state()
            guard state == "Shutdown" || slot.transition != nil else { return nil }
            pool.slots[i].transition = "Resetting"
            pool.slots[i].lease = generation
            return (slot, template, lock)
        }
        guard let (slot, template, lock) = reservation else { return false }
        defer { lock.unlock() }
        let reset = SlotReset(xcode: self, udid: id, template: template, store: store)
        let outcome = Result {
            if slot.transition != nil, try reset.sim.state() != "Shutdown" { try reset.sim.shutdown() }
            try reset.run(verified: slot.transition == nil ? slot.overridesVerified : false, clean: slot.cleanOverrides)
        }
        try store.update { pool in
            guard let i = pool.slots.firstIndex(where: { $0.udid == id && $0.lease == generation }) else {
                throw LeanSimError.invalid("Reset reservation expired.")
            }
            pool.slots[i].lease = nil
            pool.slots[i].transition = nil
            pool.slots[i].overridesVerified = nil
            pool.slots[i].ready = (try? outcome.get()) != nil
        }
        try outcome.get()
        return true
    }

    @discardableResult
    public func settlePending(store: PoolStore = PoolStore()) throws -> [String] {
        var done: [String] = []
        var failure: Error?
        for slot in try store.read().slots where slot.owner == nil && slot.ready != true {
            do { if try settleOne(slot.udid, store: store) { done.append(slot.udid) } }
            catch { failure = failure ?? error }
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
            guard !pool.slots.contains(where: { $0.template == device.udid && $0.transition != nil }) else {
                throw LeanSimError.invalid("Template has busy slots. Retry after boot or reset.")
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
            BaselineStore(state: store.directory).prune(keeping: Set(pool.slots.map(\.udid)))
            return deleted
        }
    }

    /// Templates and slots, with memory for booted slots when `measure` is set.
    public func poolStatus(measure: Bool = false, meter: any MemoryMeasuring = FootprintMeter(),
                           store: PoolStore = PoolStore()) throws -> (templates: [Pool.Template], sessions: [Session]) {
        let devices = try listDevices()
        // An inventory can predate a concurrent acquire. Never use it to prune a newer registry.
        let pool = try store.read()
        let states = Dictionary(uniqueKeysWithValues: devices.map { ($0.udid, $0.state) })
        let names = Dictionary(uniqueKeysWithValues: pool.templates.map { ($0.udid, $0.name) })
        let sessions = pool.slots.map { slot -> Session in
            var session = Session(udid: slot.udid, name: slot.name, template: names[slot.template] ?? slot.template,
                                  owner: slot.owner, acquired: slot.acquired, state: slot.transition ?? states[slot.udid] ?? "Missing")
            session.cleanup = slot.cleanup
            if slot.cleanup == "pending", let acquired = slot.acquired, Date().timeIntervalSince(acquired) > 90 {
                session.cleanup = "degraded"
            }
            if measure, session.state == "Booted", let report = try? meter.measure(udid: slot.udid) {
                session.footprintBytes = report.totalBytes
                session.processCount = report.processCount
            }
            return session
        }
        return (pool.templates, sessions)
    }
}
