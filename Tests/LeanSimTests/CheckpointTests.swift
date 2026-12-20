import Foundation
import MCP
import Testing
@testable import LeanSimCore
@testable import LeanSimMCP

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("leansim-checkpoint-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func read(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }

@Test func checkpointSaveRestoreListDelete() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let data = root.appendingPathComponent("device/data")
    let file = data.appendingPathComponent("Library/Preferences/app.plist")
    try write("onboarded", file)
    let store = CheckpointStore(directory: root.appendingPathComponent("checkpoints"))

    let saved = try store.save(udid: "U1", name: "onboarded", data: data, now: Date(timeIntervalSince1970: 100))
    #expect(saved == Checkpoint(name: "onboarded", device: "U1", created: Date(timeIntervalSince1970: 100)))
    #expect(throws: LeanSimError.self) { try store.save(udid: "U1", name: "onboarded", data: data) }

    // The device moves on; restoring brings the saved files back and drops new ones.
    try write("purchased", file)
    try write("new", data.appendingPathComponent("tmp/extra"))
    let (_, saved2) = try store.find(udid: "U1", name: "onboarded")
    try replaceDirectory(data, withCloneOf: saved2)
    #expect(try read(file) == "onboarded")
    #expect(!FileManager.default.fileExists(atPath: data.appendingPathComponent("tmp/extra").path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: data.deletingLastPathComponent().path) == ["data"])
    // The checkpoint itself is untouched by changes after the restore.
    try write("changed again", file)
    #expect(try read(saved2.appendingPathComponent("Library/Preferences/app.plist")) == "onboarded")

    _ = try store.save(udid: "U1", name: "changed", data: data, now: Date(timeIntervalSince1970: 200))
    _ = try store.save(udid: "U1", name: "onboarded", data: data, replace: true, now: Date(timeIntervalSince1970: 300))
    _ = try store.save(udid: "U2", name: "other", data: data)
    #expect(try store.list(udid: "U1").map(\.name) == ["changed", "onboarded"])
    #expect(try read(store.find(udid: "U1", name: "onboarded").1.appendingPathComponent("Library/Preferences/app.plist")) == "changed again")
    #expect(store.devices() == ["U1", "U2"])
    #expect(throws: LeanSimError.self) { try store.deleteAll(udid: "../device") }
    #expect(try read(file) == "changed again")

    try store.delete(udid: "U1", name: "changed")
    #expect(try store.list(udid: "U1").map(\.name) == ["onboarded"])
    #expect(throws: LeanSimError.self) { try store.delete(udid: "U1", name: "changed") }
    #expect(try store.deleteAll(udid: "U2") == ["other"])
    #expect(try store.deleteAll(udid: "U1") == ["onboarded"])
    #expect(store.devices().isEmpty)
}

@Test func checkpointNamesStayInsideTheStore() {
    for bad in ["", "../x", "a/b", ".hidden", String(repeating: "a", count: 65), "with space", "bad\n"] {
        #expect(throws: LeanSimError.self) { try CheckpointStore.validate(name: bad) }
    }
    for good in ["onboarded", "imported-1", "v2.purchase_made"] {
        #expect(throws: Never.self) { try CheckpointStore.validate(name: good) }
    }
}

@Test func checkpointToolsRequireName() throws {
    let restore = try #require(ToolSpec.all.first { $0.tool.name == "restore" })
    #expect(throws: LeanSimError.self) { try restore.validate(["device": "d"]) }
    #expect(throws: Never.self) { try restore.validate(["device": "d", "name": "onboarded"]) }
    let checkpoint = try #require(ToolSpec.all.first { $0.tool.name == "checkpoint" })
    #expect(throws: LeanSimError.self) { try checkpoint.validate(["device": "d", "action": "rollback"]) }
    #expect(throws: LeanSimError.self) { try checkpoint.validate(["device": "d"]) }
    #expect(throws: LeanSimError.self) { try checkpoint.validate(["device": "d", "action": "delete"]) }
    #expect(throws: Never.self) { try checkpoint.validate(["device": "d", "action": "list"]) }
}

@Test func failedClonePreservesTheLiveDataAndPreviousCheckpoint() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let data = root.appendingPathComponent("data")
    let file = data.appendingPathComponent("marker")
    let missing = root.appendingPathComponent("missing")
    let store = CheckpointStore(directory: root.appendingPathComponent("checkpoints"))
    try write("saved", file)
    _ = try store.save(udid: "U", name: "setup", data: data)
    try write("live", file)
    #expect(throws: LeanSimError.self) {
        try store.save(udid: "U", name: "setup", data: missing, replace: true)
    }
    #expect(throws: LeanSimError.self) { try replaceDirectory(data, withCloneOf: missing) }
    #expect(try read(file) == "live")
    #expect(try read(store.find(udid: "U", name: "setup").1.appendingPathComponent("marker")) == "saved")
}
