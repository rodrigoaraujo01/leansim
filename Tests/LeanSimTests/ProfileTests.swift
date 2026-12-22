import Foundation
import Testing
@testable import LeanSimCore

@Test func profileParsing() throws {
    let json = #"""
    {
      "runtime":"iOS",
      "tiers":{"safe":["a","b","a"],"aggressive":["c","b"]},
      "defaults":[
        {"domain":"global","key":"flag","type":"bool","value":false},
        {"domain":"global","key":"size","type":"int","value":3},
        {"domain":"global","key":"name","type":"string","value":"with spaces"},
        {"domain":"global","key":"languages","type":"array","value":["en","pt"]}
      ],
      "notes":{"a":"why"}
    }
    """#
    let profile = try JSONDecoder().decode(Profile.self, from: Data(json.utf8))
    #expect(profile.labels(.safe) == ["a", "b"])
    #expect(profile.categories.isEmpty)
    #expect(profile.labels(.aggressive) == ["a", "b", "c"])
    #expect(profile.notes["a"] == "why")
    #expect(profile.defaults.map(\.arguments) == [
        ["-bool", "NO"], ["-int", "3"], ["-string", "with spaces"], ["-array", "en", "pt"]
    ])
    let invalid = json.replacingOccurrences(of: "false", with: "1")
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(Profile.self, from: Data(invalid.utf8)) }
    #expect(throws: LeanSimError.self) { try Profile(runtime: "iOS", candidates: ["system/a"]) }
}

@Test(arguments: ["ios-27.2", "ios-27.3"])
func iosProfileCategoriesCoverExactlyTheTiers(name: String) throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("profiles/\(name).json")
    let profile = try Profile(path: url.path)
    let labels = profile.categories.values.flatMap(\.labels)
    #expect(labels.sorted() == profile.labels(.aggressive).sorted())
    struct Inventory: Decodable { let keep: Set<String> }
    let keep = try JSONDecoder().decode(Inventory.self, from: Data(contentsOf: url)).keep
    #expect(keep.isDisjoint(with: labels))
    #expect(keep.isSuperset(of: ["com.apple.sleepd", "com.apple.nanoregistryd"]))
    let additions = ["widgets": ["chronod"], "notifications": ["liveactivitiesd"],
                     "media": ["mediaremoted", "MediaRemoteUI"],
                     "accessibility": ["accessibility.axassetsd", "AccessibilityUIServer", "voiced", "speechmaintenanced"]]
    for (category, names) in additions {
        for name in names {
            let label = "com.apple." + name
            #expect(profile.tiers.aggressive.contains(label))
            #expect(profile.categories[category]?.labels.contains(label) == true)
            #expect(profile.notes[label] != nil)
        }
    }
}

@Test func enableTakesCategoriesAndSingleServices() throws {
    let json = """
    {"runtime":"iOS","tiers":{"safe":["com.apple.healthd","com.apple.fitnessd"],"aggressive":["com.apple.chronod"]},
     "categories":{"health":{"description":"Health","labels":["com.apple.healthd","com.apple.fitnessd"]},
                   "widgets":{"description":"Widgets","labels":["com.apple.chronod"]}}}
    """
    let profile = try JSONDecoder().decode(Profile.self, from: Data(json.utf8))
    #expect(try profile.enabledLabels(["com.apple.healthd"]) == ["com.apple.healthd"])
    #expect(try profile.enabledLabels(["com.apple.healthd", "widgets"]) == ["com.apple.healthd", "com.apple.chronod"])
    #expect(throws: LeanSimError.self) { try profile.enabledLabels(["com.apple.SpringBoard"]) }
}

@Test func invalidCategoryMembership() {
    for labels in [["a"], ["a", "a", "b"], ["a", "b", "extra"]] {
        let json = """
        {"runtime":"iOS","tiers":{"safe":["a"],"aggressive":["b"]},
         "categories":{"test":{"description":"Test","labels":\(labels)}}}
        """
        #expect(throws: LeanSimError.self) { try JSONDecoder().decode(Profile.self, from: Data(json.utf8)) }
    }
}

@Test func onlyDisabledOverridesCount() {
    let listing = #"""
        disabled services = {
            "one" => disabled
            "two" => enabled
        }
    """#
    #expect(Simulator.disabledLabels(listing) == ["one"])
}

@Test func serviceBatchValidatesEveryLabel() {
    for label in ["", "a/b", "hello world", "abc\n", "a;b", "x'echo", "$(id)", "a&b", "é", "a*"] {
        #expect(throws: LeanSimError.self) { try ServiceBatch(enable: [label]).steps() }
        #expect(throws: LeanSimError.self) { try ServiceBatch(disable: [label]).steps() }
        #expect(throws: LeanSimError.self) { try ServiceBatch(bootout: [label]).steps() }
    }
}

@Test func serviceBatchContinuesAfterFailures() throws {
    let batch = ServiceBatch(enable: ["old"], disable: ["bad", "com.test_A-1"], bootout: ["loaded"])
    let steps = try batch.steps()
    #expect(steps.map(\.actions) == [["enable"], ["disable", "bootout"], ["disable", "bootout"], ["bootout"]])
    let calls = ResultBox<[String]>(count: 1)
    calls.set(0, [])
    let lock = NSLock()
    let failures = ServiceBatch.perform(steps) { action, label in
        lock.lock(); calls.set(0, calls.values[0] + ["\(action) \(label)"]); lock.unlock()
        switch label { case "bad": return 42; case "loaded": return 3; default: return 0 }
    }
    #expect(Set(failures.map(\.label)) == ["bad", "loaded"])
    #expect(failures.contains(.init(label: "bad", action: "disable", code: 42)))
    let made = Set(calls.values[0])
    #expect(made == ["enable old", "disable bad", "disable com.test_A-1", "bootout com.test_A-1", "bootout loaded"])
}

@Test func userDomainIgnoresOverridesAndEndpoints() throws {
    let listing = """
    user/501 = {
        services = {
            0 - com.apple.loaded
            123 0 com.apple.running
        }
        endpoints = {
            0 M D com.apple.endpoint
        }
        disabled services = {
            "com.apple.missing" => disabled
        }
    }
    """
    #expect(try Simulator.userServices(listing) == ["com.apple.loaded", "com.apple.running"])
    #expect(throws: LeanSimError.self) { try Simulator.userServices("services = {") }
}

@Test func servicesAreKnownByTheirShortNames() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    for name in ["ios-27.2", "ios-27.3"] {
        let path = root.appendingPathComponent("profiles/\(name).json").path
        let profile = try Profile(path: path)
        #expect(try profile.resolve(["healthd", "com.apple.chronod", "widgets"]) == ["com.apple.healthd", "com.apple.chronod", "widgets"])
        #expect(try profile.enabledLabels(["healthd"]) == ["com.apple.healthd"])
        #expect(throws: LeanSimError.self) { try profile.resolve(["nonsense"]) }
        // A category must never share a service's short name.
        for category in profile.categories.keys {
            #expect(!profile.labels(.aggressive).contains("com.apple." + category))
        }

        var pool = Pool()
        pool.templates = [Pool.Template(udid: "T", name: "t", model: "m", runtime: profile.runtime, profile: path, tier: .aggressive,
                                        enable: ["com.apple.chronod", "com.apple.healthd"], created: Date())]
        #expect(pool.template(model: "m", runtime: profile.runtime, enable: ["healthd", "chronod"])?.udid == "T")
        #expect(pool.template(model: "m", runtime: profile.runtime, enable: ["healthd"]) == nil)
        let missing = pool.missingTemplate(model: "m", runtime: profile.runtime, enable: ["healthd"]).description
        #expect(missing.contains("--enable com.apple.healthd") && missing.contains("m [com.apple.chronod, com.apple.healthd]"))
        #expect(pool.missingTemplate(model: "m", runtime: profile.runtime, enable: ["nonsense"]).description.hasPrefix("Unknown"))
    }
}
