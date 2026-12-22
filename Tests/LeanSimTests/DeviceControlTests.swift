import Foundation
import Testing
@testable import LeanSimCore

private let sim = Simulator(xcode: Xcode(developerDir: "/fake", executable: "/usr/bin/false"),
                            udid: "AA000000-0000-0000-0000-000000000001")

private func rejects(_ body: () throws -> Any) -> Bool {
    do { _ = try body(); return false } catch LeanSimError.invalid { return true } catch { return false }
}

@Test func appDataPathsStayInsideTheContainer() throws {
    try withDirectory { dir in
        let root = dir.appendingPathComponent("container").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Documents/out"), withDestinationURL: dir)
        #expect(try Simulator.resolve(nil, in: root) == root)
        #expect(try Simulator.resolve(".", in: root) == root)
        #expect(try Simulator.resolve("Documents/a.txt", in: root).path == root.path + "/Documents/a.txt")
        #expect(try Simulator.resolve("Documents/../Library", in: root).path == root.path + "/Library")
        #expect(rejects { try Simulator.resolve("../x", in: root) })
        #expect(rejects { try Simulator.resolve("Documents/../../x", in: root) })
        #expect(rejects { try Simulator.resolve("Documents/out/secret", in: root) })
        try FileManager.default.createSymbolicLink(atPath: root.path + "/Documents/gone", withDestinationPath: dir.path + "/missing")
        #expect(rejects { try Simulator.resolve("Documents/gone/new.txt", in: root) })
        #expect(rejects { try Simulator.resolve("Documents/gone", in: root) })
        // A sibling whose name starts with the container's is still outside.
        #expect(rejects { try Simulator.resolve("../container2/x", in: root) })
    }
}

@Test func settingsAreValidatedBeforeTouchingTheDevice() {
    func set(_ change: (inout DeviceSettings) -> Void) -> Bool {
        var settings = DeviceSettings()
        change(&settings)
        return rejects { try sim.apply(settings) }
    }
    #expect(set { _ in })
    #expect(set { $0.locale = "EN" })
    #expect(set { $0.locale = "en US" })
    #expect(set { $0.statusBar = "pretty" })
    #expect(set { $0.location = "200,0" })
    #expect(set { $0.location = "lisbon" })
    #expect(set { $0.appearance = "sepia" })
}

@Test func permissionsNameAServiceAndAnApp() {
    #expect(rejects { try sim.permission(.grant, service: "notifications", bundle: "com.example.demo") })
    #expect(rejects { try sim.permission(.grant, service: "bluetooth", bundle: "com.example.demo") })
    #expect(rejects { try sim.permission(.grant, service: "camera", bundle: nil) })
    #expect(Simulator.privacyServices.contains("camera"))
}

@Test func appDataSizesAndClipping() {
    #expect(Simulator.size(602) == "602 B")
    #expect(Simulator.size(53_248) == "52.0 KB")
    #expect(Simulator.size(3 * 1_048_576) == "3.0 MB")
    let long = String(repeating: "a", count: 70_000)
    #expect(Simulator.clip(long).hasSuffix("… (truncated at 64 KB)"))
    #expect(Simulator.clip("short") == "short")
}
