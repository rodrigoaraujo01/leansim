import Foundation
import MCP
import Testing
@testable import LeanSimCore
@testable import LeanSimMCP

@Test func sqlQueriesCannotLeaveTheDatabase() throws {
    try withDirectory { dir in
        let db = dir.appendingPathComponent("app.sqlite")
        let secret = dir.appendingPathComponent("secret.txt")
        try "hello".write(to: secret, atomically: true, encoding: .utf8)
        _ = try Command(executable: "/usr/bin/sqlite3", environment: [:])
            .run([db.path, "create table notes(id integer, body text); insert into notes values (1, 'a/b'), (2, null);"])
        #expect(try SQLiteReader.query(db, "select * from notes order by id") == #"[{"id":1,"body":"a/b"},"# + "\n" + #"{"id":2,"body":null}]"#)
        #expect(try SQLiteReader.query(db, "pragma table_info(notes)").contains("body"))
        let refused = [
            "select readfile('\(secret.path)')",
            "select writefile('\(dir.path)/out.txt', 'x')",
            "select load_extension('/tmp/x')",
            "attach database '\(dir.path)/other.db' as other",
            "insert into notes values (3, 'c')",
            "pragma user_version = 3",
            "pragma writable_schema",
            "select 1; delete from notes",
        ]
        for sql in refused {
            #expect(throws: LeanSimError.self, "\(sql)") { try SQLiteReader.query(db, sql) }
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("out.txt").path))
        #expect(try SQLiteReader.query(db, "select count(*) as n from notes") == #"[{"n":2}]"#)
        // A symlinked database is refused too.
        let link = dir.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: db)
        #expect(throws: LeanSimError.self) { try SQLiteReader.query(link, "select 1") }
    }
}

@Test func containersMustBeInsideTheDevice() throws {
    try withDirectory { dir in
        let device = dir.appendingPathComponent("device/data")
        let app = device.appendingPathComponent("Containers/Data/Application/APP")
        let outside = dir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        #expect(try Simulator.checkContainer(app, device: device).path == app.resolvingSymlinksInPath().path)
        #expect(throws: LeanSimError.self) { try Simulator.checkContainer(outside, device: device) }
        #expect(throws: LeanSimError.self) { try Simulator.checkContainer(device.appendingPathComponent("Containers"), device: device) }
        #expect(throws: LeanSimError.self) {
            try Simulator.checkContainer(device.appendingPathComponent("Containers/../../../home"), device: device)
        }
        let link = device.appendingPathComponent("Containers/Shared/AppGroup/LINK")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(throws: LeanSimError.self) { try Simulator.checkContainer(link, device: device) }
    }
}

@Test func bundleIdentifiersCannotBePaths() throws {
    for good in ["com.apple.Preferences", "org.leansim.test-smoke", "a.b_c", "x"] {
        #expect(throws: Never.self) { try Simulator.validateBundle(good) }
    }
    for bad in ["", "../x", "a/b", "a..b", ".a", "a.", "a b", "~", "a\nb"] {
        #expect(throws: LeanSimError.self, "\(bad)") { try Simulator.validateBundle(bad) }
    }
    #expect(throws: LeanSimError.self) { try LaunchRecord.directory(udid: "AA000000-0000-0000-0000-000000000001", bundle: "../../x") }
    #expect(throws: LeanSimError.self) { try LaunchRecord.directory(udid: "../x", bundle: "a.b") }
}

@Test func screenshotsNeverOverwriteOtherFiles() throws {
    try withDirectory { dir in
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0])
        let existing = dir.appendingPathComponent("old.png")
        try png.write(to: existing)
        let text = dir.appendingPathComponent("notes.png")
        try "not an image".write(to: text, atomically: true, encoding: .utf8)
        let profile = dir.appendingPathComponent(".zshrc")
        try "export X=1".write(to: profile, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: existing)
        #expect(try Simulator.screenshotDestination(dir.appendingPathComponent("new.png").path).lastPathComponent == "new.png")
        #expect(try Simulator.screenshotDestination(existing.path) == existing.standardizedFileURL)
        for path in [text.path, profile.path, link.path, dir.path + "/shot.txt", dir.path + "/missing/shot.png", dir.path] {
            #expect(throws: LeanSimError.self, "\(path)") { try Simulator.screenshotDestination(path) }
        }
        #expect(try String(contentsOf: profile, encoding: .utf8) == "export X=1")
    }
}

@Test func onlyTheLeaseHolderReleasesASlot() throws {
    try withDirectory { dir in
        let command = dir.appendingPathComponent("xcrun")
        try """
        #!/bin/sh
        case "$1 $2" in
            'simctl list') cat "\(fixture.path)" ;;
            *) exit 0 ;;
        esac
        """.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let xcode = Xcode(developerDir: "/fake/Xcode", executable: command.path)
        let store = PoolStore(directory: dir.appendingPathComponent("state"))
        let checkpoints = CheckpointStore(directory: dir.appendingPathComponent("checkpoints"))
        let slot = "BB000000-0000-0000-0000-000000000002"
        try store.update { pool in
            pool.templates = [Pool.Template(udid: "AA000000-0000-0000-0000-000000000001", name: "t", model: "m", runtime: "r",
                                            profile: "/p.json", tier: .aggressive, enable: [], created: Date())]
            pool.slots = [Pool.Slot(udid: slot, name: "slot", template: "AA000000-0000-0000-0000-000000000001",
                                    owner: "agent-a", acquired: Date(), lease: "LEASE-A")]
        }
        #expect(try store.read().isManaged(slot))
        // Over MCP: another agent's lease, or none, is refused, also for destructive tools.
        let dispatcher = Dispatcher(xcode: xcode, store: store)
        #expect(dispatcher.call("release", ["device": .string(slot), "lease": "LEASE-B"]).isError == true)
        #expect(dispatcher.call("release", ["device": .string(slot)]).isError == true)
        #expect(dispatcher.call("erase", ["device": .string(slot)]).isError == true)
        #expect(dispatcher.call("erase", ["device": .string(slot), "lease": "LEASE-B"]).isError == true)
        #expect(dispatcher.call("erase", ["device": .string(slot), "lease": "LEASE-A"]).isError == false)
        #expect(try store.read().slots[0].owner == "agent-a")
        #expect(throws: LeanSimError.self) {
            try xcode.release(slot, lease: "LEASE-B", deferSettle: true, store: store, checkpoints: checkpoints)
        }
        let released = try xcode.release(slot, lease: "LEASE-A", deferSettle: true, store: store, checkpoints: checkpoints)
        #expect(released.state == "Shutdown")
        #expect(try store.read().slots[0].lease == nil)
        #expect(try store.read().slots[0].owner == nil)
    }
}
