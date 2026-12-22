import Foundation
import Testing
@testable import LeanSimCore

@Test func localesAreAcceptedInBothSpellings() throws {
    #expect(try DeviceLocale("en_US") == DeviceLocale("en-US"))
    #expect(try DeviceLocale("pt-BR").region == "pt_BR")
    #expect(try DeviceLocale("zh-Hans-CN").region == "zh_CN")
    #expect(try DeviceLocale("fr").region == "fr")
    for bad in ["", "English", "en US", "../en"] { #expect(throws: LeanSimError.self) { try DeviceLocale(bad) } }
}

@Test func aLocaleIsWrittenWithoutTouchingOtherPreferences() throws {
    try withDirectory { dir in
        let url = dir.appendingPathComponent(".GlobalPreferences.plist")
        #expect(throws: (any Error).self) { try DeviceLocale("en-US").write(to: url) }
        let before: [String: Any] = ["AppleLanguages": ["pt-BR"], "AppleLocale": "pt_BR", "Other": 7]
        try PropertyListSerialization.data(fromPropertyList: before, format: .binary, options: 0).write(to: url)
        #expect(try DeviceLocale("en-US").write(to: url))
        #expect(try !DeviceLocale("en_US").write(to: url))
        let after = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
        #expect(after?["AppleLanguages"] as? [String] == ["en-US"])
        #expect(after?["AppleLocale"] as? String == "en_US")
        #expect(after?["Other"] as? Int == 7)
    }
}
