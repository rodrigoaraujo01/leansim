import CryptoKit
import Darwin
import Foundation

/// Explicit launchd overrides of one device: label → whether it is disabled.
/// CoreSimulator keeps them by UDID outside the data directory, so restoring data does not
/// undo an agent's `launchctl enable` or `disable`.
public struct ServiceOverrides: Codable, Sendable, Equatable {
    var system: [String: Bool]
    var user: [String: Bool]

    static func parse(_ listing: String) -> [String: Bool] {
        var result = [String: Bool]()
        for line in listing.split(separator: "\n") {
            guard let match = line.firstMatch(of: /^\s*"([^"]+)"\s*=>\s*(disabled|enabled)\s*$/) else { continue }
            result[String(match.1)] = match.2 == "disabled"
        }
        return result
    }

    struct Repair: Equatable {
        let action, target: String
    }

    /// Whether every override is either the profile's or was there before the slot's first lease.
    /// With no such record (`clean` is nil), any override the profile does not explain fails.
    func matches(required: Set<String>, clean: ServiceOverrides?) -> Bool {
        required.allSatisfy { system[$0] == true }
            && Self.explained(system, required: required, clean: clean?.system)
            && Self.explained(user, required: required, clean: clean?.user)
    }

    private static func explained(_ current: [String: Bool], required: Set<String>, clean: [String: Bool]?) -> Bool {
        let clean = clean ?? [:]
        return Set(current.keys).union(clean.keys).allSatisfy { label in
            (required.contains(label) && current[label] == true) || current[label] == clean[label]
        }
    }

    /// Changes that bring the overrides back to the intended ones. Overrides nobody recorded as
    /// clean are left alone when there is no record at all: they may be the runtime's own.
    func repairs(required: Set<String>, clean: ServiceOverrides?) -> [Repair] {
        var result = required.filter { system[$0] != true }.sorted().map { Repair(action: "disable", target: "system/\($0)") }
        guard let clean else { return result }
        for (domain, current, wanted) in [("system", system, clean.system), (Simulator.userDomain, user, clean.user)] {
            for label in Set(current.keys).union(wanted.keys).sorted() where !required.contains(label) {
                let disabled = wanted[label] ?? false
                guard (current[label] ?? false) != disabled else { continue }
                result.append(Repair(action: disabled ? "disable" : "enable", target: "\(domain)/\(label)"))
            }
        }
        return result
    }
}

extension Simulator {
    func serviceOverrides() throws -> ServiceOverrides {
        ServiceOverrides(system: ServiceOverrides.parse(try launchctl(["print-disabled", "system"], timeout: 10)),
                         user: ServiceOverrides.parse(try launchctl(["print-disabled", Self.userDomain], timeout: 10)))
    }
}

/// Everything a baseline depends on. Any difference invalidates it.
struct BaselineIdentity: Codable, Equatable {
    /// 2: baselines from version 1 can hold paths into the template's files.
    var version = 2
    var udid, template: String
    /// Whole seconds, which is what the registry keeps.
    var templateCreated: Int
    var model, runtime, runtimeBuild, toolchain: String
    var tier: Tier
    var enable: [String]
    var profileDigest: String
}

struct BaselineContext {
    let identity: BaselineIdentity
    /// Labels the profile disables on this slot.
    let required: Set<String>

    /// Throws when any part is unknown, or when the profile file no longer describes the
    /// template's data; the slot then keeps using the template path.
    static func load(xcode: Xcode, udid: String, template: Pool.Template, templateData: URL) throws -> BaselineContext {
        let json = try Data(contentsOf: URL(fileURLWithPath: template.profile))
        let profile = try JSONDecoder().decode(Profile.self, from: json)
        let required = Set(profile.labels(template.tier)).subtracting(try profile.enabledLabels(Set(template.enable)))

        let recordURL = templateData.appendingPathComponent("Library/Preferences/org.leansim.profiles.plist")
        let record = try PropertyListSerialization.propertyList(from: Data(contentsOf: recordURL), format: nil) as? [String: Any]
        func values(_ key: String) throws -> Set<String> {
            guard let text = record?[key] as? String else { return [] }
            return try JSONDecoder().decode(Set<String>.self, from: Data(text.utf8))
        }
        guard profile.runtime == template.runtime, try values("owned") == required,
              try values("late") == required.intersection(profile.lateJobs), try values("enabled") == Set(template.enable) else {
            throw LeanSimError.invalid("\(template.profile) has changed since \(template.name) was created. Rebuild the template.")
        }

        struct Runtimes: Decodable {
            struct Entry: Decodable { let identifier, buildversion: String }
            let runtimes: [Entry]
        }
        let builds = try xcode.simctl(["list", "runtimes", "-j"]).decode(Runtimes.self, tool: "simctl list runtimes")
            .runtimes.filter { $0.identifier == template.runtime }.map(\.buildversion)
        guard !builds.isEmpty else { throw LeanSimError.invalid("Unknown build of \(template.runtime).") }
        struct Version: Decodable { let ProductBuildVersion: String }
        let versionURL = URL(fileURLWithPath: xcode.developerDir).deletingLastPathComponent().appendingPathComponent("version.plist")
        let toolchain = try PropertyListDecoder().decode(Version.self, from: Data(contentsOf: versionURL)).ProductBuildVersion

        let digest = SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined()
        let identity = BaselineIdentity(
            udid: udid, template: template.udid, templateCreated: Int(template.created.timeIntervalSince1970),
            model: template.model, runtime: template.runtime, runtimeBuild: Set(builds).sorted().joined(separator: ","),
            toolchain: toolchain, tier: template.tier, enable: template.enable.sorted(), profileDigest: digest)
        return BaselineContext(identity: identity, required: required)
    }
}

/// Private clean copies of slots' data: `<state dir>/baselines/<UDID>/current/{data, baseline.json}`.
/// They are not checkpoints: agents cannot list, replace or restore them, and release keeps them.
struct BaselineStore {
    struct Baseline: Codable, Equatable {
        let identity: BaselineIdentity
        let overrides: ServiceOverrides
    }

    let directory: URL
    /// Clones cost nothing at first but grow as the slot diverges, so keep room for that.
    var minFreeBytes: Int64 = 10 << 30

    init(state: URL) { directory = state.appendingPathComponent("baselines") }

    private func folder(_ udid: String) throws -> URL {
        guard UUID(uuidString: udid) != nil else { throw LeanSimError.invalid("Invalid UDID \(udid).") }
        return directory.appendingPathComponent(udid)
    }

    func dataURL(_ udid: String) throws -> URL { try folder(udid).appendingPathComponent("current/data") }

    /// The slot's baseline if it was made under exactly this identity.
    func find(_ identity: BaselineIdentity) -> Baseline? {
        guard let folder = try? folder(identity.udid).appendingPathComponent("current"),
              let json = try? Data(contentsOf: folder.appendingPathComponent("baseline.json")),
              let baseline = try? JSONDecoder().decode(Baseline.self, from: json), baseline.identity == identity,
              FileManager.default.fileExists(atPath: folder.appendingPathComponent("data").path) else { return nil }
        return baseline
    }

    /// The manifest and data appear together in one rename, so an interrupted save leaves no baseline.
    func save(_ baseline: Baseline, data: URL) throws {
        let udid = baseline.identity.udid
        try delete(udid)
        let folder = try folder(udid)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let free = try FileManager.default.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize] as? NSNumber
            guard let free, free.int64Value >= minFreeBytes else {
                throw LeanSimError.invalid("Not enough free disk space for a slot baseline.")
            }
            let staging = folder.appendingPathComponent(".staging")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            try cloneTree(data, to: staging.appendingPathComponent("data"))
            try JSONEncoder().encode(baseline).write(to: staging.appendingPathComponent("baseline.json"))
            try FileManager.default.moveItem(at: staging, to: folder.appendingPathComponent("current"))
        } catch {
            try? delete(udid)
            throw error
        }
    }

    func delete(_ udid: String) throws {
        let folder = try folder(udid)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    /// Removes the baselines of devices that are no longer slots. Call it under the registry lock.
    func prune(keeping udids: Set<String>) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where !udids.contains(name) {
            try? delete(name)
        }
    }
}

/// Returns one shut-down, unleased slot to a clean state: from its own baseline when that is
/// valid, else from the template with a settling boot, which yields the next baseline.
/// Only data just reset from the template ever becomes a baseline, never a session's.
struct SlotReset {
    let sim: Simulator
    let template: Pool.Template
    let data, templateData: URL
    var baselines: BaselineStore
    var boot: (Simulator) throws -> Void = { try $0.boot() }

    init(xcode: Xcode, udid: String, template: Pool.Template, store: PoolStore, data: URL? = nil, templateData: URL? = nil) {
        sim = Simulator(xcode: xcode, udid: udid)
        self.template = template
        self.data = data ?? sim.dataDirectory
        self.templateData = templateData ?? Simulator(xcode: xcode, udid: template.udid).dataDirectory
        baselines = BaselineStore(state: store.directory)
    }

    private func context() -> BaselineContext? {
        try? BaselineContext.load(xcode: sim.xcode, udid: sim.udid, template: template, templateData: templateData)
    }

    private func requireShutdown() throws {
        let state = try sim.state()
        guard state == "Shutdown" else { throw LeanSimError.invalid("\(sim.udid) is \(state); shut it down before resetting it.") }
    }

    /// Whether the booted device still has the overrides its baseline was made with.
    /// They cannot be read once it is shut down, so release asks first.
    func overridesVerified() -> Bool {
        guard let context = context(), let baseline = baselines.find(context.identity),
              let current = try? sim.serviceOverrides() else { return false }
        return current == baseline.overrides
    }

    /// Swaps in the slot's baseline without booting. Returns false when the template path is needed.
    func restoreBaseline(verified: Bool?) throws -> Bool {
        guard verified == true, let context = context(), baselines.find(context.identity) != nil else { return false }
        try requireShutdown()
        do {
            try replaceData(from: baselines.dataURL(sim.udid))
            return true
        } catch {
            return false
        }
    }

    struct Provisioned {
        let context: BaselineContext
        let overrides: ServiceOverrides
    }

    /// Resets the data from the template, then boots and shuts down once so its first-boot
    /// migration is done. Returns what a baseline needs, or nil if the slot cannot have one.
    func provision(clean: ServiceOverrides?) throws -> Provisioned? {
        try requireShutdown()
        try? baselines.delete(sim.udid)
        let context = context()
        try replaceData(from: templateData)
        try detachCopiedData(data, from: template.udid, to: sim.udid)
        do {
            try boot(sim)
            let overrides = try context.flatMap { try reconcile($0.required, clean: clean) }
            try sim.shutdown()
            guard let context, let overrides else { return nil }
            return Provisioned(context: context, overrides: overrides)
        } catch {
            try? sim.shutdown()
            throw error
        }
    }

    /// Saves what `provision` just left. Call it only while the slot is still held for the
    /// reset. A slot works without a baseline, so failing to save one is not an error.
    @discardableResult
    func capture(_ provisioned: Provisioned?) -> Bool {
        guard let provisioned, context()?.identity == provisioned.context.identity else { return false }
        do {
            try requireShutdown()
            try baselines.save(.init(identity: provisioned.context.identity, overrides: provisioned.overrides), data: data)
            return true
        } catch {
            return false
        }
    }

    /// The caller holds the slot lock throughout the reset.
    func run(verified: Bool?, clean: ServiceOverrides?) throws {
        if try restoreBaseline(verified: verified) { return }
        capture(try provision(clean: clean))
    }

    private func reconcile(_ required: Set<String>, clean: ServiceOverrides?) throws -> ServiceOverrides? {
        var current = try sim.serviceOverrides()
        let repairs = current.repairs(required: required, clean: clean)
        if !repairs.isEmpty {
            for repair in repairs { _ = try sim.launchctl([repair.action, repair.target]) }
            current = try sim.serviceOverrides()
        }
        return current.matches(required: required, clean: clean) ? current : nil
    }

    private func replaceData(from source: URL) throws {
        // A swap interrupted before its cleanup leaves the old session's data beside the live one.
        let device = data.deletingLastPathComponent()
        for name in try FileManager.default.contentsOfDirectory(atPath: device.path) where name.hasPrefix(".leansim-") && UUID(uuidString: String(name.dropFirst(9))) != nil {
            try FileManager.default.removeItem(at: device.appendingPathComponent(name))
        }
        try replaceDirectory(data, withCloneOf: source)
    }

    /// Drops the screen refs and app launch records that earlier sessions left on the host.
    static func clearSessionFiles(udid: String, state: URL) throws {
        guard UUID(uuidString: udid) != nil else { throw LeanSimError.invalid("Invalid UDID \(udid).") }
        for path in ["screens/\(udid).json", "apps/\(udid)"] {
            let url = state.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}
