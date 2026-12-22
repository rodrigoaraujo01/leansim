import Foundation
import MCP
import Testing
@testable import LeanSimCore
@testable import LeanSimMCP

private func template(_ udid: String, enable: [String] = []) -> Pool.Template {
    Pool.Template(udid: udid, name: "t-\(udid)", model: "iPhone 18 Pro", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
                  profile: "/p.json", tier: .aggressive, enable: enable, created: Date(timeIntervalSince1970: 0))
}

@Test func templateMatchingIgnoresCategoryOrder() {
    var pool = Pool()
    pool.templates = [template("T1"), template("T2", enable: ["notifications", "widgets"])]
    let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
    #expect(pool.template(model: "iPhone 18 Pro", runtime: runtime, enable: [])?.udid == "T1")
    #expect(pool.template(model: "iPhone 18 Pro", runtime: runtime, enable: ["widgets", "notifications"])?.udid == "T2")
    #expect(pool.template(model: "iPhone 18 Pro", runtime: runtime, enable: ["widgets"]) == nil)
    #expect(pool.template(model: "iPhone SE", runtime: runtime, enable: []) == nil)
    #expect(Pool.templateName(model: "iPhone 18 Pro", runtime: runtime, enable: ["widgets", "media"])
            == "leansim-template iPhone 18 Pro iOS-27-2 media+widgets")
    #expect(Pool.templateName(model: "iPhone SE", runtime: runtime, enable: ["widgets", "com.apple.healthd"])
        == "leansim-template iPhone SE iOS-27-2 healthd+widgets")
    #expect(Pool.templateName(model: "iPhone SE", runtime: runtime, enable: []) == "leansim-template iPhone SE iOS-27-2 lean")
}

@Test func idleSlotsAndPruning() {
    var pool = Pool()
    pool.templates = [template("T1"), template("T2")]
    pool.slots = [
        Pool.Slot(udid: "S1", name: "s1", template: "T1", owner: "agent", acquired: Date()),
        Pool.Slot(udid: "S2", name: "s2", template: "T1"),
        Pool.Slot(udid: "S3", name: "s3", template: "T1"),
        Pool.Slot(udid: "S4", name: "s4", template: "T2"),
    ]
    // Owned slots and booted slots are never handed out; ready slots come first.
    #expect(pool.idleSlot(of: "T1") { $0 != "S2" }?.udid == "S3")
    #expect(pool.idleSlot(of: "T1") { _ in true }?.udid == "S2")
    pool.slots[2].ready = true
    #expect(pool.idleSlot(of: "T1") { _ in true }?.udid == "S3")
    #expect(pool.idleSlot(of: "T1") { _ in false } == nil)
    // A slot whose template is gone stays listed, so it can be released (and deleted).
    pool.prune(existing: ["T2", "S1", "S2", "S4"])
    #expect(pool.templates.map(\.udid) == ["T2"])
    #expect(pool.slots.map(\.udid) == ["S1", "S2", "S4"])
}

@Test func storeRoundTripsAndSavesOnFailure() throws {
    try withDirectory { dir in
        let store = PoolStore(directory: dir.appendingPathComponent("state"))
        try store.update { $0.templates.append(template("T1")) }
        struct Boom: Error {}
        #expect(throws: Boom.self) {
            try store.update { pool in
                pool.slots.append(Pool.Slot(udid: "S1", name: "s1", template: "T1"))
                throw Boom()
            }
        }
        let pool = try store.update { $0 }
        #expect(pool.templates == [template("T1")])
        #expect(pool.slots.map(\.udid) == ["S1"])
        let text = try String(contentsOf: store.file, encoding: .utf8)
        #expect(text.contains("\"created\" : \"1970-01-01T00:00:00Z\""))
    }
}

@Test func hostMemoryIsAPercentage() {
    #expect((0...100).contains(HostMemory.availablePercent()))
}

@Test func poolToolsTakeNoDeviceExceptRelease() throws {
    func schema(_ name: String) -> [String: Value]? {
        ToolSpec.all.first { $0.tool.name == name }?.tool.inputSchema.objectValue
    }
    let acquire = try #require(schema("acquire"))
    #expect(acquire["properties"]?.objectValue?["device"] == nil)
    #expect(acquire["required"] == ["model", "runtime", "owner"])
    #expect(schema("pool")?["required"] == [])
    #expect(schema("release")?["required"] == ["device", "lease"])
    #expect(schema("erase")?["properties"]?.objectValue?["lease"] != nil)
    #expect(schema("tap")?["properties"]?.objectValue?["lease"] == nil)
    let dispatcher = Dispatcher(xcode: Xcode(developerDir: "/fake", executable: "/usr/bin/false"))
    #expect(dispatcher.call("acquire", ["model": "iPhone 18 Pro", "runtime": "x"]).isError == true)
    #expect(dispatcher.call("acquire", ["device": "x", "model": "a", "runtime": "b", "owner": "c"]).isError == true)
}

@Test func staleInventoryNeverPrunesANewLease() throws {
    try withDirectory { dir in
        let store = PoolStore(directory: dir)
        let fake = dir.appendingPathComponent("simctl")
        try Data("#!/bin/sh\necho '{\"devices\":{}}'\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let xcode = Xcode(developerDir: "/fake", executable: fake.path)
        try store.update {
            $0.templates = [template("T")]
            $0.slots = [Pool.Slot(udid: "S", name: "new", template: "T", owner: "agent", lease: "secret")]
            $0.managed = ["M"]
        }
        let before = try store.read()
        let result = try xcode.poolStatus(store: store)
        #expect(result.sessions.first?.state == "Missing")
        #expect(result.sessions.first?.lease == nil)
        #expect(try store.read() == before)
    }
}

@Test func bootAdmissionRejectsPressureUnknownAndLowDisk() throws {
    let ample: Int64 = 10_000_000_000
    try BootAdmission(available: 35, pressure: 1, diskBytes: ample).check(minimum: 20)
    for sample in [BootAdmission(available: 35, pressure: 2, diskBytes: ample),
                   BootAdmission(available: nil, pressure: 1, diskBytes: ample),
                   BootAdmission(available: 90, pressure: nil, diskBytes: ample),
                   BootAdmission(available: 90, pressure: 1, diskBytes: 1024),
                   BootAdmission(available: 19, pressure: 1, diskBytes: ample)] {
        #expect(throws: LeanSimError.self) { try sample.check(minimum: 20) }
    }
}

@Test func bootPermitIsExclusiveAndReleasedAfterFailure() throws {
    try withDirectory { dir in
        let url = dir.appendingPathComponent("lock")
        #expect(throws: LeanSimError.self) {
            try BootAdmission.serialized(at: url) {
                try BootAdmission.serialized(at: url, timeout: 0) {}
            }
        }
        try BootAdmission.serialized(at: url, timeout: 0) {}
    }
}

@Test func activeSnapshotCannotBeStolenOrReleased() throws {
    try withDirectory { dir in
        let id = "AA000000-0000-0000-0000-000000000001"
        let store = PoolStore(directory: dir)
        let fake = dir.appendingPathComponent("simctl")
        try Data("#!/bin/sh\ncat '\(fixture.path)'\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let xcode = Xcode(developerDir: "/fake", executable: fake.path)
        let lock = try #require(try store.claim(id))
        defer { lock.unlock() }
        try store.update { pool in
            pool.templates = [template("T")]
            var slot = Pool.Slot(udid: id, name: "busy", template: "T", lease: "reservation")
            slot.transition = "Resetting"
            pool.slots = [slot]
        }
        let before = try store.read()
        #expect(before.idleSlot(of: "T", isShutdown: { _ in true }) == nil)
        #expect(try xcode.settlePending(store: store).isEmpty)
        #expect(throws: LeanSimError.self) { try xcode.release(id, store: store) }
        #expect(try xcode.poolStatus(store: store).sessions.first?.state == "Resetting")
        #expect(try store.read() == before)
        lock.unlock()
        let recovered = try #require(try store.claim(id))
        recovered.unlock()
    }
}

@Test func refreshPublishesOnlyOneReplacementAndKeepsExistingLeases() throws {
    var pool = Pool()
    try pool.publish(template("A"), replacing: nil)
    pool.slots = [Pool.Slot(udid: "S", name: "active", template: "A", owner: "user", lease: "private")]
    try pool.publish(template("B"), replacing: "A")
    #expect(throws: LeanSimError.self) { try pool.publish(template("C"), replacing: "A") }
    #expect(pool.templates.count == 2 && pool.templates.first?.retired == true)
    #expect(pool.template(model: template("A").model, runtime: template("A").runtime, enable: [])?.udid == "B")
    #expect(pool.slots.first?.lease == "private")
}

/// A process started by another thread briefly shares every open descriptor, so closing the
/// lock's own copy does not release it yet.
@Test func unlockIsImmediateWhileProcessesStart() throws {
    try withDirectory { dir in
        let url = dir.appendingPathComponent("lock")
        let spawners = DispatchGroup()
        for _ in 0..<4 {
            DispatchQueue.global().async(group: spawners) {
                for _ in 0..<40 {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
                    try? process.run()
                    process.waitUntilExit()
                }
            }
        }
        var late = 0
        while spawners.wait(timeout: .now()) == .timedOut {
            guard let lock = try FileLock(trying: url) else { late += 1; continue }
            lock.unlock()
        }
        #expect(late == 0)
    }
}
