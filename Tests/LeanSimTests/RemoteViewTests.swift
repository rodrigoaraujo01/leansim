import Foundation
import Testing
@testable import LeanSimCore

private typealias Node = [String: Any]

private func node(_ type: String, _ label: String?, _ frame: (Double, Double, Double, Double), pid: Int = 1,
                  value: String? = nil, id: String? = nil, _ children: [Node] = []) -> Node {
    var n: Node = ["type": type, "pid": pid, "enabled": true, "children": children,
                   "frame": ["x": frame.0, "y": frame.1, "width": frame.2, "height": frame.3]]
    if let label { n["AXLabel"] = label }
    if let value { n["AXValue"] = value }
    if let id { n["AXUniqueId"] = id }
    return n
}

/// An app whose tree lists only its own elements, with another process's view drawn over it at
/// `offset` from the frames that view reports.
private final class LayeredDriver: InputDriver, @unchecked Sendable {
    var trees: [[Node]]
    var remote: [Node]
    var offset = 0.0
    var modal = true
    var sent: [Input] = []
    var probes = 0
    var failure: (any Error)?

    init(app: [Node], remote: [Node] = []) {
        trees = [[LayeredDriver.application(app)]]
        self.remote = remote
    }
    static func application(_ children: [Node]) -> Node { node("Application", "Demo", (0, 0, 400, 800), children) }

    func send(_ input: Input) throws { sent.append(input) }
    func uiTree(timeout: Double) throws -> Data {
        try JSONSerialization.data(withJSONObject: trees.count > 1 ? trees.removeFirst() : trees[0])
    }
    func withHitTest<T>(_ body: (HitTest) throws -> T) throws -> T? {
        if let failure { throw failure }
        return try body { x, y in
            self.probes += 1
            func top(_ nodes: [Node], _ y: Double) -> Node? {
                nodes.last { RemoteView.frame($0)!.contains(x, y) }.map { n in
                    top(n["children"] as? [Node] ?? [], y) ?? n
                }
            }
            if let found = top(self.remote, y - self.offset) { return found }
            return self.modal && !self.remote.isEmpty ? nil : top(self.trees[0], y)
        }
    }
}

private func withLoop(_ driver: LayeredDriver, _ body: (AgentLoop) throws -> Void) throws {
    try withDirectory { dir in
        var loop = AgentLoop(udid: "U", driver: driver, cache: ScreenCache(directory: dir))
        loop.interval = 0.01
        loop.settleTimeout = 0.5
        loop.steadyTimeout = 0.5
        try body(loop)
    }
}

private var appRows: [Node] { (0..<16).map { node("Button", "Row \($0)", (0, Double($0) * 50, 400, 50)) } }

/// Like the Health permission sheet: rows of a title and a switch, reported relative to the sheet.
private var sheet: [Node] { [node("Group", nil, (0, 0, 400, 740), pid: 2, [
    node("Heading", "Access", (100, 20, 200, 24), pid: 2),
    node("StaticText", "Select All", (20, 80, 360, 50), pid: 2),
    node("CheckBox", "Steps", (20, 200, 360, 52), pid: 2, value: "0", id: "steps", [
        node("StaticText", "Steps", (40, 215, 80, 20), pid: 2),
        node("CheckBox", "Steps", (300, 212, 60, 28), pid: 2, value: "0", id: "steps.switch"),
    ]),
    node("CheckBox", "Weight", (20, 300, 360, 52), pid: 2, value: "1", id: "weight"),
])] }

@Test func aSheetOfAnotherProcessReplacesTheAppBehindIt() throws {
    let driver = LayeredDriver(app: appRows, remote: sheet)
    driver.offset = 60
    try withLoop(driver) { loop in
        let screen = try loop.screen()
        #expect(screen.compact == """
        Demo · 400×800
        -- a view from another process, read point by point; small items may be missing --
            heading "Access"
            text "Select All"
        e1  checkBox "Steps" value="0" id=steps.switch
        e2  checkBox "Weight" value="1" id=weight
        """)
        // Its frames are relative to the sheet; the tap goes where the switch is on screen.
        _ = try loop.tap(ref: "e1")
        guard case .tap(.checkBox(let x, let y)) = driver.sent.last else { Issue.record("No tap"); return }
        #expect(x == 330 && abs(y - 286) <= 12)
        _ = try loop.tap(label: "Weight")
        guard case .tap(.checkBox(_, let weight)) = driver.sent.last else { Issue.record("No tap"); return }
        #expect(abs(weight - 386) <= 12)
        // Nothing behind the sheet can be tapped by mistake.
        #expect(throws: LeanSimError.self) { try loop.tap(label: "Row 3") }
        #expect(driver.sent.count == 2)
        // An expectation sees into it.
        #expect(try loop.screen(expecting: ScreenExpectation(text: "select all", timeout: 1)).warning == nil)
        try driver.waitFor(id: "weight", timeout: 1)
    }
}

@Test func aViewInsideTheAppKeepsTheControlsAroundIt() throws {
    // Like a page in Safari: the toolbar is the app's, the page another process's.
    let bar = [node("Button", "Back", (0, 740, 60, 50)), node("Button", "Hidden", (0, 300, 400, 50))]
    let driver = LayeredDriver(app: bar, remote: [node("StaticText", "A page", (0, 60, 400, 600), pid: 2)])
    driver.modal = false
    try withLoop(driver) { loop in
        let screen = try loop.screen()
        #expect(screen.elements.compactMap(\.label) == ["Back", "A page"])
        #expect(screen.element(ref: "e1")?.label == "Back")
        // The mark survives the cache but adds nothing to the output.
        #expect(!String(decoding: try JSONEncoder().encode(screen), as: UTF8.self).contains("owners"))
    }
}

@Test func anOrdinaryScreenCostsThreeProbes() throws {
    let driver = LayeredDriver(app: appRows)
    try withLoop(driver) { loop in
        let screen = try loop.screen()
        #expect(screen.elements.count == 16)
        #expect(screen.warning == nil)
        #expect(driver.probes == 3)
    }
}

@Test func whatCannotBeReadIsReported() throws {
    let covered = LayeredDriver(app: appRows, remote: [node("Group", nil, (-9, -9, 1, 1), pid: 2)])
    try withLoop(covered) { loop in
        let screen = try loop.screen()
        #expect(screen.warning?.contains("screenshot") == true)
        #expect(screen.elements.count == 16)
    }
    let failing = LayeredDriver(app: appRows)
    failing.failure = LeanSimError.invalid("Update AXe")
    try withLoop(failing) { loop in
        let warning = try loop.screen().warning
        #expect(warning?.contains("Update AXe") == true)
    }
}

@Test func offsetsNeedClearEvidence() {
    func hit(_ y: Double, _ reported: Double, _ height: Double = 40) -> (x: Double, y: Double, node: [String: Any]) {
        (50, y, node("Button", "b", (0, reported, 100, height)))
    }
    #expect(RemoteView.offset(of: [hit(110, 100), hit(160, 150), hit(210, 200)]) == (0, 0))
    // One point in a gap that answered with a neighbor does not move everything.
    #expect(RemoteView.offset(of: [hit(110, 100), hit(160, 150), hit(210, 200), hit(255, 200), hit(310, 300)]).1 == 0)
    let shifted = RemoteView.offset(of: [hit(170, 100), hit(220, 150), hit(265, 200), hit(371, 300), hit(480, 300)]).1
    #expect((45...70).contains(shifted))
    #expect(RemoteView.offset(of: []) == (0, 0))
}

@Test func aTapWaitsForAScrollingRow() throws {
    func list(_ y: Double) -> [Node] { [LayeredDriver.application([node("Button", "Row 7", (0, y, 400, 50))])] }
    let driver = LayeredDriver(app: [])
    let empty = [LayeredDriver.application([node("Button", "Row 1", (0, 100, 400, 50))])]
    // Not there yet, then moving, then still.
    driver.trees = [empty, list(700), list(500), list(420), list(400), list(400)]
    try withLoop(driver) { loop in
        _ = try loop.tap(label: "Row 7")
        guard case .tap(.point(_, let y)) = driver.sent.first else { Issue.record("No tap"); return }
        #expect(y == 425)
        // Where the last screen had it: no second read.
        driver.trees = [list(400), list(0)]
        _ = try loop.tap(label: "Row 7", hold: 1.5)
        guard case .press(.point(_, let held), let seconds) = driver.sent.last else { Issue.record("No press"); return }
        #expect(held == 425 && seconds == 1.5)
    }
}
