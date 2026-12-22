import Foundation
import Testing
@testable import LeanSimCore

private let slotID = "BB000000-0000-0000-0000-000000000002"
private let templateID = "AA000000-0000-0000-0000-000000000001"
private let runtimeID = "com.apple.CoreSimulator.SimRuntime.iOS-27-3"

/// A slot and its template as directories, and a fake simctl that keeps the slot's state
/// and launchd overrides in files. No simulator is involved.
private final class Bench {
    let root: URL
    let store: PoolStore
    var boots = 0

    init(_ root: URL) throws {
        self.root = root
        store = PoolStore(directory: root.appendingPathComponent("state"))
        try write("Shutdown", "device-state")
        try write("", "system")
        try write("", "user")
        try setBuild("24C64")
        try setToolchain("27C47")
        try setProfile(["com.a", "com.b"])
        try write("template", "template/data/marker")
        let record = try PropertyListSerialization.data(fromPropertyList: ["owned": #"["com.a","com.b"]"#], format: .binary, options: 0)
        let recordURL = root.appendingPathComponent("template/data/Library/Preferences/org.leansim.profiles.plist")
        try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try record.write(to: recordURL)
        try write("old session", "slot/data/marker")
        try write(#"""
        #!/bin/sh
        cd "\#(root.path)" || exit 1
        case "$2 $3" in
            'list devices')
                echo "{\"devices\":{\"\#(runtimeID)\":[{\"name\":\"slot\",\"udid\":\"\#(slotID)\",\"state\":\"$(cat device-state)\",\"isAvailable\":true}]}}" ;;
            'list runtimes') cat runtimes ;;
            "shutdown \#(slotID)") printf Shutdown > device-state ;;
            "spawn \#(slotID)")
                [ "$(cat device-state)" = Booted ] || exit 1
                domain=${6%%/*}
                if [ "$5" = print-disabled ]; then cat "$domain"; exit; fi
                label=${6##*/}
                grep -v "\"$label\"" "$domain" > next
                echo "\"$label\" => ${5}d" >> next
                mv next "$domain" ;;
            *) exit 1 ;;
        esac
        """#, "xcrun")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("xcrun").path)
    }

    func write(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func read(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }

    func setBuild(_ build: String) throws {
        try write(#"{"runtimes":[{"identifier":"\#(runtimeID)","buildversion":"\#(build)"}]}"#, "runtimes")
    }
    func setToolchain(_ build: String) throws {
        let url = root.appendingPathComponent("Xcode/version.plist")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(["ProductBuildVersion": build]).write(to: url)
    }
    func setProfile(_ labels: [String], note: String = "") throws {
        let json: [String: Any] = ["runtime": runtimeID, "tiers": ["safe": labels, "aggressive": [String]()], "notes": ["n": note]]
        try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: root.appendingPathComponent("profile.json"))
    }

    func template(created: Double = 0) -> Pool.Template {
        Pool.Template(udid: templateID, name: "t", model: "iPhone 18 Pro", runtime: runtimeID,
                      profile: root.appendingPathComponent("profile.json").path, tier: .aggressive, enable: [],
                      created: Date(timeIntervalSince1970: created))
    }

    func reset(template: Pool.Template? = nil) -> SlotReset {
        let xcode = Xcode(developerDir: root.appendingPathComponent("Xcode/Developer").path,
                          executable: root.appendingPathComponent("xcrun").path)
        var reset = SlotReset(xcode: xcode, udid: slotID, template: template ?? self.template(), store: store,
                              data: root.appendingPathComponent("slot/data"), templateData: root.appendingPathComponent("template/data"))
        reset.baselines.minFreeBytes = 0
        reset.boot = { [self] _ in
            boots += 1
            try write("Booted", "device-state")
            if try read("system").isEmpty { try write("\"com.a\" => disabled\n\"com.b\" => disabled\n", "system") }
            try write("migrated", "slot/data/migration")
        }
        return reset
    }

    /// An agent's session, then what release does. Returns whether it needed a settling boot.
    func session(template: Pool.Template? = nil, clean: ServiceOverrides? = nil, _ body: () throws -> Void = {}) throws -> Bool {
        try write("Booted", "device-state")
        try write("private", "slot/data/marker")
        try write("private", "slot/data/tmp/extra")
        try body()
        let reset = reset(template: template)
        let verified = try read("device-state") == "Booted" && reset.overridesVerified()
        try write("Shutdown", "device-state")
        let before = boots
        try reset.run(verified: verified, clean: clean)
        #expect(try read("slot/data/marker") == "template")
        #expect(try read("slot/data/migration") == "migrated")
        #expect(!exists("slot/data/tmp/extra"))
        #expect(try read("device-state") == "Shutdown")
        return boots > before
    }

    var hasBaseline: Bool { exists("state/baselines/\(slotID)/current/baseline.json") }
}

private func withBench(_ body: (Bench) throws -> Void) throws { try withDirectory { try body(Bench($0)) } }

@Test func existingSlotGetsABaselineFromTheTemplateThenResetsWithoutBooting() throws {
    try withBench { bench in
        // The first reset comes from the template, never from the session's data.
        let first = try bench.session()
        #expect(first)
        #expect(try bench.read("state/baselines/\(slotID)/current/data/marker") == "template")
        #expect(try bench.read("state/baselines/\(slotID)/current/data/migration") == "migrated")
        for _ in 0..<3 { #expect(try !bench.session()) }
        #expect(bench.boots == 1)
        // The baseline is a separate copy: sessions do not write through to it.
        #expect(try bench.read("state/baselines/\(slotID)/current/data/marker") == "template")
        #expect(!bench.exists("state/baselines/\(slotID)/current/data/tmp/extra"))
    }
}

@Test func resetSlotNeverPointsIntoItsTemplate() throws {
    try withBench { bench in
        func path(_ udid: String) -> String { "/Users/x/Library/Developer/CoreSimulator/Devices/\(udid)/data/Library/a.db" }
        try bench.write(path(templateID), "template/data/var/db/lsd/com.apple.LaunchServices-1-v2.csstore")
        try bench.write("keep", "template/data/var/db/lsd/other.db")
        let asset = "private/var/MobileAsset/AssetsV2/persisted/AutoAssetLocker/one.state"
        try bench.write(path(templateID), "template/data/\(asset)")
        let inner = try PropertyListSerialization.data(fromPropertyList: ["snapshot": path(templateID)], format: .binary, options: 0)
        let prefs = try PropertyListSerialization.data(fromPropertyList: ["nested": inner, "two": path(templateID)], format: .binary, options: 0)
        try prefs.write(to: bench.root.appendingPathComponent("template/data/Library/Preferences/com.apple.springboard.plist"))
        for (name, target) in [("active", path(templateID)), ("outside", "/usr/lib"), ("relative", "a.db")] {
            try FileManager.default.createSymbolicLink(atPath: bench.root.appendingPathComponent("template/data/Library/\(name)").path,
                                                       withDestinationPath: target)
        }
        _ = try bench.session()

        for data in ["slot/data", "state/baselines/\(slotID)/current/data"] {
            #expect(!bench.exists("\(data)/var/db/lsd/com.apple.LaunchServices-1-v2.csstore"))
            #expect(try bench.read("\(data)/var/db/lsd/other.db") == "keep")
            #expect(try bench.read("\(data)/\(asset)") == path(slotID))
            func link(_ name: String) throws -> String {
                try FileManager.default.destinationOfSymbolicLink(atPath: bench.root.appendingPathComponent("\(data)/Library/\(name)").path)
            }
            #expect(try link("active") == path(slotID))
            #expect(try link("outside") == "/usr/lib")
            #expect(try link("relative") == "a.db")
            let bytes = try Data(contentsOf: bench.root.appendingPathComponent("\(data)/Library/Preferences/com.apple.springboard.plist"))
            let plist = try #require(try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
            #expect(plist["two"] as? String == path(slotID))
            let nested = try PropertyListSerialization.propertyList(from: try #require(plist["nested"] as? Data), format: nil) as? [String: String]
            #expect(nested == ["snapshot": path(slotID)])
        }
        // The template itself is only read.
        #expect(bench.exists("template/data/var/db/lsd/com.apple.LaunchServices-1-v2.csstore"))
        #expect(try Data(contentsOf: bench.root.appendingPathComponent("template/data/Library/Preferences/com.apple.springboard.plist")) == prefs)
    }
}

@Test func anyIdentityDriftInvalidatesTheBaseline() throws {
    try withBench { bench in
        #expect(try bench.session())
        try bench.setBuild("24C65")
        #expect(try bench.session())
        #expect(try !bench.session())
        try bench.setToolchain("27C48")
        #expect(try bench.session())
        #expect(try !bench.session())
        try bench.setProfile(["com.a", "com.b"], note: "edited")
        #expect(try bench.session())
        #expect(try !bench.session())
        #expect(try bench.session(template: bench.template(created: 60)))
        #expect(try !bench.session(template: bench.template(created: 60)))
        // The profile no longer describes the template: no baseline until it is rebuilt.
        try bench.setProfile(["com.a", "com.b", "com.c"])
        #expect(try bench.session())
        #expect(try bench.session())
        #expect(!bench.hasBaseline)
    }
}

@Test func changedOverridesForceTheTemplatePathAndAreRepaired() throws {
    try withBench { bench in
        #expect(try bench.session())
        // An agent re-enabled a service the profile disables.
        #expect(try bench.session { try bench.write("\"com.a\" => enabled\n\"com.b\" => disabled\n", "system") })
        #expect(ServiceOverrides.parse(try bench.read("system")) == ["com.a": true, "com.b": true])
        #expect(try !bench.session())
        // An override of unknown origin is never recorded as clean.
        #expect(try bench.session { try bench.write("\"com.x\" => disabled\n", "user") })
        #expect(!bench.hasBaseline)
        try bench.write("", "user")
        #expect(try bench.session())
        // Overrides cannot be read from a device the agent shut down itself.
        #expect(try bench.session { try bench.write("Shutdown", "device-state") })
        #expect(try !bench.session())
    }
}

@Test func overridesRecordedBeforeTheFirstLeaseAreClean() throws {
    let required: Set<String> = ["a"]
    let clean = ServiceOverrides(system: ["a": true, "stock": true], user: [:])
    #expect(clean.matches(required: required, clean: clean))
    #expect(!clean.matches(required: required, clean: nil))
    #expect(clean.repairs(required: required, clean: nil).isEmpty)
    let changed = ServiceOverrides(system: ["stock": false], user: ["x": true])
    #expect(!changed.matches(required: required, clean: clean))
    #expect(changed.repairs(required: required, clean: clean) == [
        .init(action: "disable", target: "system/a"), .init(action: "disable", target: "system/stock"),
        .init(action: "enable", target: "user/\(getuid())/x"),
    ])
    #expect(ServiceOverrides.parse("disabled services = {\n\t\"a\" => disabled\n\t\"b\" => enabled\n}\n") == ["a": true, "b": false])
}

@Test func interruptedWorkLeavesNoResidueAndNoHalfBaseline() throws {
    try withBench { bench in
        #expect(try bench.session())
        // A swap killed before its cleanup left the old session's data beside the live one.
        #expect(try !bench.session { try bench.write("private", "slot/.leansim-00000000-0000-0000-0000-000000000001/marker") })
        #expect(!bench.exists("slot/.leansim-00000000-0000-0000-0000-000000000001"))
        // A save killed before its rename is no baseline.
        let folder = bench.root.appendingPathComponent("state/baselines/\(slotID)")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("current"), to: folder.appendingPathComponent(".staging"))
        #expect(try bench.session())
        #expect(!bench.exists("state/baselines/\(slotID)/.staging"))
        #expect(try !bench.session())
        // Baseline data that went missing falls back to the template.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("current/data"))
        #expect(try bench.session())
    }
}

@Test func resetRefusesARunningDeviceAndSavesNothingFromIt() throws {
    try withBench { bench in
        try bench.write("Booted", "device-state")
        #expect(throws: LeanSimError.self) { try bench.reset().run(verified: nil, clean: nil) }
        #expect(try bench.read("slot/data/marker") == "old session")
        #expect(bench.boots == 0)
        try bench.write("Shutdown", "device-state")
        let reset = bench.reset()
        let provisioned = try reset.provision(clean: nil)
        #expect(provisioned != nil)
        // Someone booted it before the copy.
        try bench.write("Booted", "device-state")
        #expect(!reset.capture(provisioned))
        #expect(!bench.hasBaseline)
    }
}

@Test func lowDiskSpaceSkipsTheBaseline() throws {
    try withBench { bench in
        var reset = bench.reset()
        reset.baselines.minFreeBytes = .max
        try reset.run(verified: nil, clean: nil)
        #expect(try bench.read("slot/data/marker") == "template")
        #expect(!bench.hasBaseline)
    }
}

@Test func baselinesOfRemovedSlotsAndSessionFilesAreDeleted() throws {
    try withBench { bench in
        #expect(try bench.session())
        let baselines = BaselineStore(state: bench.store.directory)
        baselines.prune(keeping: [slotID])
        #expect(bench.hasBaseline)
        baselines.prune(keeping: [])
        #expect(!bench.exists("state/baselines/\(slotID)"))
        #expect(throws: LeanSimError.self) { try baselines.delete("../state") }

        try bench.write("{}", "state/screens/\(slotID).json")
        try bench.write("{}", "state/screens/\(templateID).json")
        try bench.write("log", "state/apps/\(slotID)/a.b/stdout.log")
        try SlotReset.clearSessionFiles(udid: slotID, state: bench.store.directory)
        #expect(!bench.exists("state/screens/\(slotID).json"))
        #expect(!bench.exists("state/apps/\(slotID)"))
        #expect(bench.exists("state/screens/\(templateID).json"))
        #expect(throws: LeanSimError.self) { try SlotReset.clearSessionFiles(udid: "..", state: bench.store.directory) }
    }
}

@Test func registriesFromBeforeBaselinesStillLoad() throws {
    let slot = try JSONDecoder.pool.decode(Pool.Slot.self, from: Data(#"{"udid":"S","name":"s","template":"T","ready":true}"#.utf8))
    #expect(slot.ready == true)
    #expect(slot.overridesVerified == nil)
    #expect(slot.cleanOverrides == nil)
}
