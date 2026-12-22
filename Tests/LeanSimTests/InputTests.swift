import Foundation
import os
import LeanSimCore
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
