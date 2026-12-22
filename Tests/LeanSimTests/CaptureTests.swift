import Foundation
import MCP
import Testing
@testable import LeanSimCore
@testable import LeanSimMCP

@Test func buildSettingsPickTheApp() throws {
    let json = """
    [{"target":"Kit","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.framework","TARGET_BUILD_DIR":"/d","WRAPPER_NAME":"Kit.framework"}},
     {"target":"App","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.application","TARGET_BUILD_DIR":"/d/Debug-iphonesimulator","WRAPPER_NAME":"App.app","PRODUCT_BUNDLE_IDENTIFIER":"com.x.app"}}]
    """
    let app = try Xcode.application(fromBuildSettings: Data(json.utf8))
    #expect(app.path == "/d/Debug-iphonesimulator/App.app")
    #expect(app.bundleID == "com.x.app")
    #expect(throws: LeanSimError.self) { try Xcode.application(fromBuildSettings: Data("[]".utf8)) }
}

@Test func derivedDataIsStablePerProjectAndScheme() {
    let a = BuildRequest(path: "/p/App.xcodeproj", scheme: "App")
    #expect(a.derivedData == BuildRequest(path: "/p/./App.xcodeproj", scheme: "App").derivedData)
    #expect(a.derivedData != BuildRequest(path: "/p/App.xcodeproj", scheme: "Other").derivedData)
    #expect(BuildRequest(path: "/p/W.xcworkspace", scheme: "S").containerFlag == "-workspace")
}

@Test func variantLocaleAndLabel() {
    let v = CaptureVariant(device: "iPhone 18 Pro", appearance: "dark", locale: "pt-BR")
    #expect(v.localeArguments == ["-AppleLanguages", "(pt-BR)", "-AppleLocale", "pt_BR"])
    #expect(CaptureVariant(device: "d", locale: "en").localeArguments == ["-AppleLanguages", "(en)"])
    #expect(v.label == "iPhone_18_Pro-pt-BR-dark")
}

@Test func captureAndRunAppValidate() throws {
    let capture = ToolSpec.all.first { $0.tool.name == "capture" }!
    try capture.validate(["bundle": "a.b", "variants": [["device": "d", "appearance": "dark"]], "clean_status_bar": true])
    #expect(throws: LeanSimError.self) { try capture.validate(["bundle": "a.b", "variants": ["d"]]) }
    #expect(throws: LeanSimError.self) { try capture.validate(["bundle": "a.b"]) }
    let run = ToolSpec.all.first { $0.tool.name == "run_app" }!
    try run.validate(["devices": ["d"], "project": "/p/A.xcodeproj", "scheme": "A"])
    #expect(throws: LeanSimError.self) { try run.validate(["devices": ["d"], "project": "/p", "scheme": "A", "device": "d"]) }
}

private let bootedUDID = "AA000000-0000-0000-0000-000000000001"
private let onePixel = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

/// An xcrun that logs each call to `calls`, builds com.x.app and answers for a booted device.
private func fakeXcode(_ dir: URL) throws -> Xcode {
    let command = dir.appendingPathComponent("xcrun")
    try onePixel.write(to: dir.appendingPathComponent("pixel.png"))
    let settings = #"[{"target":"App","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.application","TARGET_BUILD_DIR":"/d","WRAPPER_NAME":"App.app","PRODUCT_BUNDLE_IDENTIFIER":"com.x.app"}}]"#
    try """
    #!/bin/sh
    echo "$@" >>"\(dir.path)/calls"
    case "$1 $2" in
      'simctl list') cat "\(fixture.path)" ;;
      'simctl ui') if test $# = 4; then case "$4" in appearance) echo light ;; *) echo large ;; esac; fi ;;
      'simctl io') cp "\(dir.path)/pixel.png" "$6" ;;
      'simctl install'|'simctl status_bar') exit 0 ;;
      xcodebuild*) case "$*" in *-showBuildSettings*) echo '\(settings)' ;; esac ;;
      *) exit 1 ;;
    esac
    """.write(to: command, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
    return Xcode(developerDir: "/fake/Xcode", executable: command.path)
}

private func calls(_ dir: URL) throws -> [String] {
    try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n").map(String.init)
}

@Test func captureLooksDevicesUpOnceAndStartsVariantsFromTheFoundSettings() throws {
    try withDirectory { dir in
        let xcode = try fakeXcode(dir)
        var request = CaptureRequest(bundleID: "com.x.app", variants: [
            CaptureVariant(device: bootedUDID, appearance: "dark"),
            CaptureVariant(device: bootedUDID, contentSize: "small"),
            CaptureVariant(device: bootedUDID.lowercased(), locale: "en"),
        ], outDir: dir.appendingPathComponent("out").path)
        request.settle = 0
        request.cleanStatusBar = true
        let launches = ResultBox<[String]>(count: 1)
        let results = try xcode.capture(request, resolved: nil) { _, args in launches.set(0, args) }
        #expect(results.map(\.error) == [nil, nil, nil])
        #expect(results.map(\.variant.label) == request.variants.map(\.label))
        #expect(results.allSatisfy { FileManager.default.fileExists(atPath: $0.path ?? "") })
        #expect(launches.values == [["-AppleLanguages", "(en)"]])
        let calls = try calls(dir)
        #expect(calls.filter { $0.hasPrefix("simctl list") }.count == 1)
        #expect(!calls.contains { $0.contains("terminate") })
        let changes = calls.filter { $0.hasPrefix("simctl ui") }.map { $0.split(separator: " ").dropFirst(3).joined(separator: " ") }
        #expect(changes == ["appearance", "content_size", "appearance dark", "appearance light",
                            "content_size small", "content_size large"])
        #expect(calls.filter { $0.contains("status_bar") && $0.contains("override") }.count == 1)
        #expect(calls.last?.hasSuffix("clear") == true)
    }
}

@Test func captureUsesTheCheckedDevicesAndReportsLaunchFailures() throws {
    try withDirectory { dir in
        let xcode = try fakeXcode(dir)
        let resolved = try xcode.resolveDevices([bootedUDID, bootedUDID])
        #expect(resolved.count == 1)
        var request = CaptureRequest(bundleID: "com.x.app", variants: [CaptureVariant(device: bootedUDID)], outDir: dir.path)
        request.settle = 0
        let failed = try xcode.capture(request, resolved: resolved) { _, _ in throw LeanSimError.invalid("no app") }
        #expect(failed.map(\.error) == ["no app"])
        // One lookup, then one to see whether the device went down. It did not, so no boot.
        let calls = try calls(dir)
        #expect(calls.filter { $0.hasPrefix("simctl list") }.count == 2)
        #expect(!calls.contains { $0.contains("bootstatus") })
        #expect(throws: LeanSimError.self) { try xcode.capture(request, resolved: [:]) { _, _ in } }
    }
}

@Test func stableFrameStopsAtTheFirstRepeat() {
    var frames = [1, 2, 3, 3, 4].map { Data([$0]) }
    #expect(CaptureSession.stableFrame(timeout: 10, interval: 0) { frames.removeFirst() } == Data([3]))
    #expect(frames == [Data([4])])
    var count: UInt8 = 0
    let last = CaptureSession.stableFrame(timeout: 0.05, interval: 0.02) { count += 1; return Data([count]) }
    #expect(last == Data([count]))
}

@Test func runAppChecksAccessThenInstallsWithoutLaunching() throws {
    try withDirectory { dir in
        try BuildLocks.$directory.withValue(dir.appendingPathComponent("locks")) {
            let store = PoolStore(directory: dir.appendingPathComponent("state"))
            let dispatcher = Dispatcher(xcode: try fakeXcode(dir), store: store)
            let args: [String: Value] = ["devices": [.string(bootedUDID)], "project": .string(dir.path), "scheme": "App",
                                         "launch": false, "jobs": 2]
            let variants: Value = [["device": .string(bootedUDID)], ["device": .string(bootedUDID), "appearance": "dark"]]
            #expect(dispatcher.call("run_app", args).isError == true)
            #expect(dispatcher.call("capture", ["bundle": "com.x.app", "variants": variants]).isError == true)
            #expect(try calls(dir).allSatisfy { $0.hasPrefix("simctl list") })
            #expect(try calls(dir).count == 2)

            try store.markManaged(bootedUDID)
            #expect(dispatcher.call("run_app", args).isError == false)
            let run = try calls(dir).dropFirst(2)
            #expect(run.filter { $0.hasPrefix("simctl list") }.count == 2) // before and after the build
            #expect(run.contains { $0.hasSuffix("-jobs 2 build -quiet") })
            #expect(run.last == "simctl install \(bootedUDID) /d/App.app")
            #expect(dispatcher.call("run_app", args.merging(["jobs": 0]) { $1 }).isError == true)
        }
    }
}

@Test func buildsQueuePerDerivedDataAndAcrossTheMac() throws {
    try withDirectory { dir in
        try BuildLocks.$directory.withValue(dir) {
            let app = BuildRequest(path: "/p/A.xcodeproj", scheme: "A")
            let first = try BuildLocks.derivedData(app, timeout: 0)
            #expect(throws: LeanSimError.self) { try BuildLocks.derivedData(app, timeout: 0) }
            let other = try BuildLocks.derivedData(BuildRequest(path: "/p/B.xcodeproj", scheme: "B"), timeout: 0)
            first.unlock()
            let again = try BuildLocks.derivedData(app, timeout: 0)
            let slots = try (0..<BuildLocks.concurrentBuilds).map { _ in try BuildLocks.slot(timeout: 0) }
            #expect(throws: LeanSimError.self) { try BuildLocks.slot(timeout: 0) }
            slots[0].unlock()
            try BuildLocks.slot(timeout: 0).unlock()
            slots[1].unlock()
            other.unlock()
            again.unlock()
        }
    }
}

@Test func capturePreviewsAreOptional() throws {
    try withDirectory { dir in
        let path = dir.appendingPathComponent("a.png").path
        try onePixel.write(to: URL(fileURLWithPath: path))
        let variant = CaptureVariant(device: "d")
        let good = CaptureResult(variant: variant, path: path, seconds: 1, error: nil)
        let bad = CaptureResult(variant: variant, path: nil, seconds: 1, error: "no")
        #expect(try Dispatcher.captureReply([good, bad], scale: 1, previews: true).content.count == 3)
        let paths = try Dispatcher.captureReply([good, bad], scale: 1, previews: false)
        #expect(paths.content.count == 2)
        #expect(paths.isError == false)
        #expect(try Dispatcher.captureReply([bad], scale: 1, previews: false).isError == true)
    }
}
