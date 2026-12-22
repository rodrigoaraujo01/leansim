import Foundation
import os
@testable import LeanSimCore
import Testing

private struct TestDriver: InputDriver {
    func send(_ input: Input) throws {}
    func uiTree(timeout: Double) throws -> Data {
        Data(#"[{"children":[{"AXLabel":"Software Update","AXUniqueId":"updates","role":"button"}]}]"#.utf8)
    }
}

@Test func selectors() throws {
    let driver = TestDriver()
    try driver.waitFor(text: "update")
    try driver.waitFor(id: "updates")
    #expect(throws: LeanSimError.self) { try driver.waitFor(text: "button", timeout: 0.01) }
    #expect(throws: LeanSimError.self) { try driver.waitFor(text: "Update", id: "updates") }
    #expect(throws: LeanSimError.self) { try TapTarget(x: 1, y: nil, id: nil, label: nil) }
    #expect(throws: LeanSimError.self) { try TapTarget(x: 1, y: 2, id: "updates", label: nil) }
}

private final class StartingDriver: InputDriver, Sendable {
    private let attempts = OSAllocatedUnfairLock(initialState: 0)
    func send(_ input: Input) throws {}
    func uiTree(timeout: Double) throws -> Data {
        try attempts.withLock { count in
            count += 1
            if count == 1 {
                throw LeanSimError.timedOut(tool: "axe describe-ui", stderr: "")
            }
            if count == 2 {
                throw LeanSimError.command(tool: "axe", status: 1,
                                           stderr: "Error: Timed out creating the simulator remote automation session")
            }
            return Data(#"[{"AXLabel":"Ready"}]"#.utf8)
        }
    }
}

@Test func waitDuringBoot() throws {
    try StartingDriver().waitFor(text: "Ready", timeout: 2)
}

/// Parsed trees only: asking for the raw data means the tree would be parsed twice.
private struct ParsedDriver: InputDriver {
    func send(_ input: Input) throws {}
    func uiTree(timeout: Double) throws -> Data { throw LeanSimError.invalid("Raw tree read") }
    func uiTreeObject(timeout: Double) throws -> Any { [["AXLabel": "Ready"]] }
}

@Test func waitsUseTheParsedTree() throws {
    try ParsedDriver().waitFor(text: "Ready", timeout: 1)
}

@Test func aPressIsATapThatLasts() {
    #expect(AXe.tap(.point(1, 2)) == ["tap", "-x", "1.0", "-y", "2.0"])
    #expect(AXe.tap(.checkBox(1, 2)).suffix(2) == ["--hold", "0.15"])
    #expect(AXe.tap(.checkBox(1, 2), hold: 1).suffix(2) == ["--hold", "1.0"])
    #expect(AXe.tap(.id("a"), hold: 2) == ["tap", "--id=a", "--hold", "2.0"])
}

private struct FailingDriver: InputDriver {
    let stderr: String
    func send(_ input: Input) throws { throw LeanSimError.command(tool: "axe tap", status: 1, stderr: stderr) }
    func uiTree(timeout: Double) throws -> Data { Data("[]".utf8) }
}

@Test func anUnknownIdWasNotTapped() {
    func message(_ stderr: String) -> String {
        do { try FailingDriver(stderr: stderr).deliver(.tap(.id("nope"))); return "" } catch { return "\(error)" }
    }
    #expect(message("Error: No accessibility element matched --id 'nope'.").hasPrefix("Input not sent"))
    #expect(message("Error: something else").hasPrefix("Input result uncertain"))
}
