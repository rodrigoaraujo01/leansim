import Foundation
import Testing
@testable import LeanSimCore

private let deviceID = "CC000000-0000-0000-0000-000000000003"

/// A shut-down copy of a lean device, and a fake simctl whose launchd takes its overrides
/// from the file at boot, or ignores it. Every call is appended to `calls`.
private func withClone(readsFile: Bool, _ body: (Simulator, URL) throws -> Void) throws {
    try withDirectory { dir in
        let preferences = dir.appendingPathComponent("devices/\(deviceID)/data/Library/Preferences")
        try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["owned": #"["com.a","com.b"]"#], format: .binary, options: 0)
            .write(to: preferences.appendingPathComponent("org.leansim.profiles.plist"))
        try Data("Shutdown".utf8).write(to: dir.appendingPathComponent("device-state"))
        try Data().write(to: dir.appendingPathComponent("disabled"))
        let fake = dir.appendingPathComponent("xcrun")
        try Data(#"""
        #!/bin/sh
        cd "\#(dir.path)" || exit 1
        shift
        file="com.apple.CoreSimulator.SimDevice.\#(deviceID)/disabled.plist"
        case "$*" in
            'list devices -j')
                echo "{\"devices\":{\"r\":[{\"name\":\"d\",\"udid\":\"\#(deviceID)\",\"state\":\"$(cat device-state)\",\"isAvailable\":true}]}}" ;;
            bootstatus*)
                printf Booted > device-state
                if \#(readsFile) && [ -f "$file" ]; then
                    sed -n 's|.*<key>\(.*\)</key>.*|"\1" => disabled|p' "$file" > disabled
                fi
                echo "boot with $(wc -l < disabled | tr -d ' ') disabled" >> calls ;;
            shutdown*) printf Shutdown > device-state; echo shutdown >> calls ;;
            *'defaults read org.leansim.profiles owned') echo '["com.a","com.b"]' ;;
            *'launchctl print-disabled system') cat disabled ;;
            *'launchctl list') echo 'PID Status Label' ;;
            *'launchctl disable system/'*) echo "\"${*##*/}\" => disabled" >> disabled ;;
            *) echo "unexpected: $*" >&2; exit 1 ;;
        esac
        """#.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        var xcode = Xcode(developerDir: "/fake", executable: fake.path)
        xcode.devicesRoot = dir.appendingPathComponent("devices")
        xcode.overridesRoot = dir
        try body(Simulator(xcode: xcode, udid: deviceID), dir)
    }
}

private func calls(_ dir: URL) throws -> [String] {
    try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n").map(String.init)
}

@Test func aCloneBootsLeanTheFirstTime() throws {
    try withClone(readsFile: true) { sim, dir in
        #expect(!sim.keepsOverridesInFile())
        try sim.bootAndRepair()
        #expect(try calls(dir) == ["boot with 2 disabled"])
        #expect(sim.keepsOverridesInFile())
    }
}

@Test func aRuntimeThatIgnoresTheFileIsStillRepaired() throws {
    try withClone(readsFile: false) { sim, dir in
        try sim.bootAndRepair()
        #expect(try calls(dir) == ["boot with 0 disabled", "shutdown", "boot with 2 disabled"])
    }
}

@Test func aBootedDeviceKeepsItsFile() throws {
    try withClone(readsFile: true) { sim, dir in
        try Data("Booted".utf8).write(to: dir.appendingPathComponent("device-state"))
        #expect(try !sim.writeLostOverrides())
        #expect(!FileManager.default.fileExists(atPath: sim.overridesFile.folder.path))
    }
}

@Test func overridesFileKeepsWhatItDoesNotDisable() throws {
    try withDirectory { dir in
        let file = OverridesFile(udid: deviceID, root: dir)
        #expect(try file.read().isEmpty)
        #expect(try !file.disable([]))
        #expect(try file.disable(["com.a"]))
        #expect(try !file.disable(["com.a"]))
        try PropertyListSerialization.data(fromPropertyList: ["com.a": false, "com.kept": false, "com.off": true], format: .xml, options: 0)
            .write(to: file.file)
        #expect(try file.disable(["com.a", "com.b"]))
        #expect(try file.read() == ["com.a": true, "com.b": true, "com.kept": false, "com.off": true])
        #expect(try FileManager.default.attributesOfItem(atPath: file.folder.path)[.posixPermissions] as? Int == 0o700)
        #expect(throws: LeanSimError.self) { try file.disable(["not a label"]) }
        // Contents of another shape are never overwritten.
        try Data("<plist><array/></plist>".utf8).write(to: file.file)
        #expect(throws: (any Error).self) { try file.disable(["com.c"]) }
        #expect(try String(contentsOf: file.file, encoding: .utf8) == "<plist><array/></plist>")
    }
}

@Test func overridesFileRefusesALinkedFolder() throws {
    try withDirectory { dir in
        let file = OverridesFile(udid: deviceID, root: dir)
        let other = dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: file.folder, withDestinationURL: other)
        #expect(throws: LeanSimError.self) { try file.disable(["com.a"]) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }
}
