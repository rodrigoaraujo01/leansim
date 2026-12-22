import Foundation

public enum Tier: String, Codable, Sendable { case safe, aggressive }

public struct Profile: Decodable, Sendable {
    public struct Tiers: Decodable, Sendable {
        public let safe, aggressive: [String]
    }

    public struct Category: Codable, Sendable {
        public let description: String
        public let labels: [String]
    }

    public struct Preference: Decodable, Sendable {
        let domain, key: String
        let arguments: [String]

        enum Keys: CodingKey { case domain, key, type, value }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            domain = try c.decode(String.self, forKey: .domain)
            key = try c.decode(String.self, forKey: .key)
            switch try c.decode(String.self, forKey: .type) {
            case "bool": arguments = ["-bool", try c.decode(Bool.self, forKey: .value) ? "YES" : "NO"]
            case "int": arguments = ["-int", String(try c.decode(Int.self, forKey: .value))]
            case "string": arguments = ["-string", try c.decode(String.self, forKey: .value)]
            case "array": arguments = ["-array"] + (try c.decode([String].self, forKey: .value))
            default: throw LeanSimError.invalid("Unsupported defaults type for \(domain).\(key).")
            }
        }
    }

    public let runtime: String
    public let tiers: Tiers
    public let categories: [String: Category]
    public let defaults: [Preference]
    public let notes: [String: String]
    /// Jobs launchd loads into the user domain from NanoLaunchDaemons ~15 s after boot. They
    /// ignore `launchctl disable`, so leansim boots them out after every boot instead.
    /// Each must also be in a tier, which is what gives it a category.
    public let lateJobs: [String]

    public init(from decoder: Decoder) throws {
        enum Keys: CodingKey { case runtime, tiers, categories, defaults, notes, lateJobs }
        let c = try decoder.container(keyedBy: Keys.self)
        runtime = try c.decode(String.self, forKey: .runtime)
        tiers = try c.decode(Tiers.self, forKey: .tiers)
        defaults = try c.decodeIfPresent([Preference].self, forKey: .defaults) ?? []
        notes = try c.decodeIfPresent([String: String].self, forKey: .notes) ?? [:]
        lateJobs = try c.decodeIfPresent([String].self, forKey: .lateJobs) ?? []
        try Self.validate(tiers.safe + tiers.aggressive)
        let tiered = Set(tiers.safe + tiers.aggressive)
        if let stray = lateJobs.first(where: { !tiered.contains($0) }) {
            throw LeanSimError.invalid("Late job \(stray) is in no tier.")
        }
        if let groups = try c.decodeIfPresent([String: Category].self, forKey: .categories) {
            var remaining = Set(tiers.safe + tiers.aggressive)
            for (name, category) in groups {
                for label in category.labels where remaining.remove(label) == nil {
                    throw LeanSimError.invalid("Duplicate or unknown label in category \(name): \(label)")
                }
            }
            guard remaining.isEmpty else {
                throw LeanSimError.invalid("Missing categories for: \(remaining.sorted().joined(separator: ", "))")
            }
            categories = groups
        } else {
            categories = [:]
        }
    }

    public init(path: String) throws {
        self = try JSONDecoder().decode(Profile.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    init(runtime: String, candidates: [String]) throws {
        try Self.validate(candidates)
        self.runtime = runtime
        tiers = Tiers(safe: candidates, aggressive: [])
        categories = [:]
        defaults = []
        notes = [:]
        lateJobs = []
    }

    static func validate(_ labels: [String]) throws {
        for label in labels where label.wholeMatch(of: /[A-Za-z0-9._-]+/) == nil {
            throw LeanSimError.invalid("Invalid launchd label: \(label)")
        }
    }

    public func labels(_ tier: Tier) -> [String] {
        var seen = Set<String>()
        return (tiers.safe + (tier == .aggressive ? tiers.aggressive : [])).filter { seen.insert($0).inserted }
    }

    /// Each name as the profile spells it: a category, or a service with or without `com.apple.`.
    public func resolve(_ names: [String]) throws -> [String] {
        let known = Set(tiers.safe + tiers.aggressive)
        return try names.map { name in
            if known.contains(name) || categories[name] != nil { return name }
            if known.contains("com.apple." + name) { return "com.apple." + name }
            throw LeanSimError.invalid("Unknown profile category or service '\(name)'. Categories: \(categories.keys.sorted().joined(separator: ", ")). "
                + "A single service is named by its launchd label, such as com.apple.healthd or healthd.")
        }
    }

    /// The labels to leave running. A name is a category or one service from a tier.
    func enabledLabels(_ names: Set<String>) throws -> Set<String> {
        Set(try resolve(Array(names)).flatMap { categories[$0]?.labels ?? [$0] })
    }
}

public struct ProfileStatus: Codable, Sendable {
    public let udid: String
    public let disabled, managed, notFound, enabled: [String]

    public var summary: String {
        let features = enabled.isEmpty ? "" : " · \(enabled.joined(separator: ", ")) enabled"
        return """
        \(disabled.count) disabled\(features)
        Disabled: \(disabled.joined(separator: ", "))
        Managed by leansim: \(managed.joined(separator: ", "))
        Not loaded yet (disabled for when they load): \(notFound.joined(separator: ", "))
        """
    }
}

extension Simulator {
    func launchctl(_ arguments: [String], timeout: Double = 30) throws -> String {
        try xcode.simctl(["spawn", udid, "launchctl"] + arguments, timeout: timeout).text
    }

    func jobs(timeout: Double = 30) throws -> [String: String] {
        var jobs = [String: String]()
        for line in try launchctl(["list"], timeout: timeout).split(separator: "\n").dropFirst() {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 3 { jobs[String(fields[2])] = String(fields[0]) }
        }
        return jobs
    }

    private func run(_ batch: ServiceBatch) throws {
        guard !batch.labels.isEmpty else { return }
        let steps = try batch.steps()
        let xcode = xcode, udid = udid
        var failures = ServiceBatch.perform(steps) { action, label in
            do {
                _ = try xcode.simctl(["spawn", udid, "launchctl", action, "system/\(label)"], timeout: 60)
                return 0
            } catch LeanSimError.command(_, let status, _) {
                return Int(status)
            } catch {
                return -1
            }
        }
        // Booting out a dependency may already have removed another job.
        if failures.contains(where: { $0.action == "bootout" }) {
            let loaded = try jobs()
            failures.removeAll { $0.action == "bootout" && loaded[$0.label] == nil }
        }
        if !failures.isEmpty {
            let details = failures.map { "\($0.action) \($0.label) exited \($0.code)" }
            throw LeanSimError.invalid("launchctl failed: " + details.joined(separator: ", "))
        }
    }

    func writeDefault(_ domain: String, _ key: String, _ arguments: [String]) throws {
        try xcode.simctl(["spawn", udid, "defaults", "write", domain, key] + arguments)
    }

    // Store ownership in the simulator so clones inherit it and erasing clears it.
    private func profileValues(_ key: String) throws -> Set<String> {
        do {
            let output = try xcode.simctl(["spawn", udid, "defaults", "read", "org.leansim.profiles", key])
            return try JSONDecoder().decode(Set<String>.self, from: Data(output.text.utf8))
        } catch LeanSimError.command(_, _, let stderr) where stderr.contains("not found") || stderr.contains("does not exist") || stderr.contains("Could not find") {
            return []
        }
    }

    private func record(_ key: String, _ values: Set<String>) throws {
        let json = String(decoding: try JSONEncoder().encode(values.sorted()), as: UTF8.self)
        try writeDefault("org.leansim.profiles", key, ["-string", json])
    }

    public func apply(_ profile: Profile, tier: Tier = .safe, enable: [String] = []) throws -> ProfileStatus {
        let enabled = Set(try profile.resolve(enable))
        let exempt = try profile.enabledLabels(enabled)
        let device = try xcode.listDevices(device: udid)[0]
        guard device.runtime == profile.runtime else {
            throw LeanSimError.invalid("Profile for \(profile.runtime) cannot be applied to \(device.runtime).")
        }
        guard device.state == "Booted" else { throw LeanSimError.invalid("Boot \(udid) before applying a profile.") }
        let before = try profileStatus()
        let disabled = Set(before.disabled)
        let loaded = try jobs()
        let labels = profile.labels(tier).filter { !exempt.contains($0) }
        // A previous apply may have used a more aggressive tier.
        let restore = before.managed.filter { exempt.contains($0) }
        // launchctl disable accepts nonexistent names. Only claim currently loaded
        // services, and never take ownership of another tool's overrides.
        // Some jobs (the watch companions, bulletindistributord) are loaded only a while
        // after boot. launchctl disable still holds them when they load, so they are
        // disabled and owned like the rest, and reported as not loaded yet.
        let missing = labels.filter { loaded[$0] == nil && !disabled.contains($0) }
        let newlyDisabled = labels.filter { !disabled.contains($0) }
        // Keep ownership recoverable even if only part of the batch succeeds.
        let owned = Set(before.managed).union(newlyDisabled)
        if !newlyDisabled.isEmpty { try record("owned", owned) }
        let alreadyDisabled = labels.filter { loaded[$0] != nil && disabled.contains($0) }
        try run(ServiceBatch(enable: restore, disable: newlyDisabled.filter { loaded[$0] != nil },
                             bootout: alreadyDisabled, disableOnly: missing))
        if !restore.isEmpty { try record("owned", owned.subtracting(restore)) }
        if enabled != Set(before.enabled) { try record("enabled", enabled) }
        let late = Set(profile.lateJobs.filter { labels.contains($0) })
        if late != (try profileValues("late")) { try record("late", late) }
        try bootOutLateJobs(timeout: 0)
        for pref in profile.defaults { try writeDefault(pref.domain, pref.key, pref.arguments) }
        let after = try profileStatus()
        return ProfileStatus(udid: udid, disabled: after.disabled, managed: after.managed,
                             notFound: missing, enabled: after.enabled)
    }

    /// Disables the services this device records as leansim's when launchd has lost some
    /// of them disabled: a clone, or a device whose overrides CoreSimulator forgot.
    /// Returns whether it changed anything; the caller reboots so the change takes hold.
    func restoreLostOverrides() throws -> Bool {
        let owned = try profileValues("owned")
        guard !owned.isEmpty else { return false }
        let disabled = try Self.disabledLabels(launchctl(["print-disabled", "system"]))
        let missing = owned.subtracting(disabled)
        guard !missing.isEmpty else { return false }
        let loaded = try jobs()
        let labels = missing.sorted()
        try run(ServiceBatch(disable: labels.filter { loaded[$0] != nil },
                             disableOnly: labels.filter { loaded[$0] == nil }))
        return true
    }

    public func resetProfile() throws -> ProfileStatus {
        let status = try profileStatus()
        try run(ServiceBatch(enable: status.managed))
        try record("owned", [])
        try record("late", [])
        if !status.enabled.isEmpty { try record("enabled", []) }
        return try profileStatus()
    }
}

extension Xcode {
    public func createLeanDevice(name: String, model: String, runtime: String,
                                 profile: String = "stock", tier: Tier = .safe, enable: [String] = []) throws -> String {
        let settings = profile == "stock" ? nil : try Profile(path: profile)
        if !enable.isEmpty {
            guard let settings else { throw LeanSimError.invalid("Enabling categories requires a profile.") }
            _ = try settings.enabledLabels(Set(enable))
        }
        let id = try create(name: name, model: model, runtime: runtime)
        guard let settings else { return id }
        let sim = Simulator(xcode: self, udid: id)
        do {
            try sim.boot()
            _ = try sim.apply(settings, tier: tier, enable: enable)
            try sim.shutdown()
            return id
        } catch {
            try? sim.shutdown()
            try sim.delete()
            throw error
        }
    }
}

extension Simulator {
    static func disabledLabels(_ listing: String) -> Set<String> {
        Set(listing.split(separator: "\n").compactMap { line in
            guard let match = line.firstMatch(of: /^\s*"([^"]+)"\s*=>\s*disabled\s*$/) else { return nil }
            return String(match.1)
        })
    }

    /// A simulator runs as the Mac user who booted it, so its launchd user domain has that uid.
    /// 501 is only the first account on a Mac, and any other domain is refused.
    static var userDomain: String { "user/\(getuid())" }

    /// Only the services section describes loaded labels. Disabled overrides
    /// and Mach endpoints elsewhere in the domain are not loaded services.
    static func userServices(_ listing: String) throws -> Set<String> {
        var labels = Set<String>()
        var inside = false
        for line in listing.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if !inside { inside = text == "services = {"; continue }
            if text == "}" { return labels }
            if let label = text.split(whereSeparator: \.isWhitespace).last { labels.insert(String(label)) }
        }
        throw LeanSimError.invalid("Cannot read launchctl \(userDomain) services.")
    }

    /// One domain query per poll, with a second query to verify removals.
    /// A zero timeout requests a single pass when applying a profile.
    @discardableResult
    public func bootOutLateJobs(timeout: Double = 60, quiet: Double = 25) throws -> [String] {
        try cleanLateJobs(timeout: timeout, quiet: quiet, stillCurrent: { true })
    }

    func cleanLateJobs(timeout: Double = 60, quiet: Double = 25,
                       stillCurrent: () throws -> Bool) throws -> [String] {
        var pending = try profileValues("late")
        guard !pending.isEmpty else { return [] }
        try Profile.validate(Array(pending))
        let now = { ProcessInfo.processInfo.systemUptime }
        let start = now()
        let deadline = start + (timeout > 0 ? timeout : 15)
        var done = Set<String>()
        func run(_ args: [String]) throws -> String {
            guard try stillCurrent() else { throw LeanSimError.invalid("Boot generation changed.") }
            let remaining = deadline - now()
            guard remaining > 0 else {
                throw LeanSimError.timedOut(tool: "late jobs", stderr: "Cleanup deadline exceeded.")
            }
            return try launchctl(args, timeout: min(15, remaining))
        }
        func loaded() throws -> Set<String> {
            try Self.userServices(run(["print", Self.userDomain]))
        }
        repeat {
            let targets = try pending.intersection(loaded())
            if !targets.isEmpty {
                for label in targets.sorted() {
                    // A related service can disappear during bootout. Verify the end state.
                    _ = try? run(["bootout", "\(Self.userDomain)/\(label)"])
                }
                let remaining = try targets.intersection(loaded())
                guard remaining.isEmpty else {
                    throw LeanSimError.invalid("Late jobs still loaded: \(remaining.sorted().joined(separator: ", "))")
                }
                pending.subtract(targets)
                done.formUnion(targets)
            }
            let end = done.isEmpty ? min(deadline, start + quiet) : deadline
            if timeout <= 0 || pending.isEmpty || now() >= end { break }
            Thread.sleep(forTimeInterval: max(0, min(2, end - now())))
        } while now() < deadline
        return done.sorted()
    }

    public func profileStatus() throws -> ProfileStatus {
        let disabled = try Self.disabledLabels(launchctl(["print-disabled", "system"]))
        let owned = try profileValues("owned").intersection(disabled)
        return try ProfileStatus(udid: udid, disabled: disabled.sorted(), managed: owned.sorted(),
                                 notFound: [], enabled: profileValues("enabled").sorted())
    }
}
