import Foundation
import Testing
@testable import LeanSimCore

func withDirectory(_ body: (URL) throws -> Void) throws {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: url) }
    try body(url)
}

@Test func discovery() throws {
    try withDirectory { apps in
        func makeXcode(_ name: String, _ version: String) throws -> String {
            let contents = apps.appendingPathComponent(name + ".app/Contents")
            let developer = contents.appendingPathComponent("Developer")
            let bin = developer.appendingPathComponent("usr/bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try PropertyListEncoder().encode(["CFBundleShortVersionString": version])
                .write(to: contents.appendingPathComponent("Info.plist"))
            #expect(FileManager.default.createFile(atPath: bin.appendingPathComponent("simctl").path,
                                                   contents: Data(), attributes: [.posixPermissions: 0o755]))
            return developer.path
        }
        let old = try makeXcode("Xcode-old", "27.2")
        let new = try makeXcode("Xcode", "27.10")
        #expect(try Xcode.discover(override: old, selected: { new }, applications: apps) == old)
        #expect(try Xcode.discover(override: nil, selected: { old }, applications: apps) == old)
        let fallback = try Xcode.discover(override: nil, selected: { "/Library/Developer/CommandLineTools" }, applications: apps)
        #expect(URL(fileURLWithPath: fallback).resolvingSymlinksInPath() == URL(fileURLWithPath: new).resolvingSymlinksInPath())
        #expect(throws: LeanSimError.self) {
            try Xcode.discover(override: "/missing", selected: { new }, applications: apps)
        }
    }
}

let fixture = Bundle.module.url(forResource: "devices", withExtension: "json", subdirectory: "Fixtures")!

@Test func inventory() throws {
    let list = try JSONDecoder().decode(Inventory.self, from: Data(contentsOf: fixture))
    #expect(list.all.count == 3)
    #expect(list.all.first?.isAvailable == false)
    #expect(try list.resolve("Unique").runtime == "com.apple.CoreSimulator.SimRuntime.iOS-27-2")
    #expect(try list.resolve("aa000000-0000-0000-0000-000000000001").state == "Booted")
    for unsafe in ["Twin", "all", "booted", "unavailable"] {
        #expect(throws: LeanSimError.self) { try list.resolve(unsafe) }
    }
}

@Test func commandError() throws {
    do {
        _ = try Command(executable: "/bin/sh", environment: [:]).run(["-c", "echo diagnostic >&2; exit 7"])
        Issue.record("Expected a failed command")
    } catch LeanSimError.command(_, let status, let stderr) {
        #expect(status == 7)
        #expect(stderr == "diagnostic")
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["LEANSIM_INTEGRATION"] == "1"))
func lifecycle() throws {
    let xcode = try Xcode()
    let id = try xcode.create(name: "leansim-test-\(UUID())", model: "iPhone 18 Pro",
                              runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2")
    let simulator = Simulator(xcode: xcode, udid: id)
    defer {
        try? simulator.shutdown()
        do { try simulator.delete() } catch { Issue.record(error) }
    }
    try simulator.boot()
    try withDirectory { dir in
        let url = dir.appendingPathComponent("test.png")
        let png = try simulator.screenshot(path: url.path)
        #expect(png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        #expect(try Data(contentsOf: url) == png)
    }
}

@Test func malformedJSON() throws {
    let output = Output(data: Data("{}".utf8), stderr: "missing device set")
    do {
        _ = try output.decode(Inventory.self, tool: "simctl list")
        Issue.record("Expected malformed JSON error")
    } catch LeanSimError.malformed(let tool, _, let diagnostic) {
        #expect(tool == "simctl list")
        #expect(diagnostic == "missing device set")
    }
}

@Test func timeout() throws {
    do {
        _ = try Command(executable: "/bin/sleep", environment: [:]).run(["5"], timeout: 0.05)
        Issue.record("Expected timeout")
    } catch LeanSimError.timedOut(let tool, _) {
        #expect(tool == "sleep 5")
    }
}
