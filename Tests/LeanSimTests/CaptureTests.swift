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
