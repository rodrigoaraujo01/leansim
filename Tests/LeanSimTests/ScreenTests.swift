import Foundation
import Testing
@testable import LeanSimCore

private func node(_ type: String, _ label: String? = nil, value: Any? = nil, id: String? = nil,
                  frame: (Double, Double, Double, Double) = (0, 0, 100, 40), enabled: Bool = true,
                  actions: [String] = [], children: [[String: Any]] = []) -> [String: Any] {
    var n: [String: Any] = ["type": type, "enabled": enabled, "custom_actions": actions, "children": children,
                            "frame": ["x": frame.0, "y": frame.1, "width": frame.2, "height": frame.3], "pid": 42]
    if let label { n["AXLabel"] = label }
    if let value { n["AXValue"] = value }
    if let id { n["AXUniqueId"] = id }
    return n
}

private func tree(_ children: [[String: Any]], app: String = "Demo") -> Data {
    try! JSONSerialization.data(withJSONObject: [node("Application", app, frame: (0, 0, 402, 874), children: children)])
}

@Test func compactScreenKeepsWhatAnAgentNeeds() throws {
    let data = tree([
        node("Heading", "General", frame: (16, 60, 200, 40)),
        node("Heading", "General", frame: (16, 120, 300, 40)),
        node("Group", children: [
            node("Button", "About", id: "general.about", frame: (16, 200, 370, 52), children: [
                node("StaticText", "About", frame: (34, 210, 80, 28)),
                node("Image", "chevron.forward", id: "chevron.forward", frame: (350, 220, 7, 12)),
            ]),
        ]),
        node("Group", id: "label-view", actions: ["Edit"]),
        node("StaticText", "1, First step", frame: (40, 300, 300, 36), children: [
            node("StaticText", "1", frame: (40, 302, 10, 16)),
        ]),
        node("RadioButton", "Chats", value: 1, frame: (100, 790, 90, 54)),
        node("RadioButton", "Settings", value: 0, frame: (200, 790, 90, 54)),
        node("Slider", "Vertical scroll bar, 1 page", value: "0%", frame: (369, 108, 30, 584)),
        node("TextField", value: "Search", frame: (16, 400, 370, 36)),
        node("Button", "Next page", frame: (16, 2000, 100, 44)),
        node("Button", "Done", frame: (300, 60, 80, 44), enabled: false),
        node("Keyboard", frame: (0, 600, 402, 274)),
    ])
    let screen = try Screen(axe: data)
    #expect(screen.compact == """
    Demo · 402×874 · keyboard up
        heading "General"
    e1  button "About" id=general.about
        text "1, First step"
    e2  tab "Chats" selected
    e3  tab "Settings"
    e4  textField value="Search"
    e5  button "Done" disabled
    """)
    #expect(screen.element(ref: "e1")?.key == "Button|About|general.about|0")
    #expect(screen.pid == 42)
    let home = try Screen(axe: tree([node("Button", "Safari")], app: " "))
    #expect(home.app == "Home Screen")
}

private final class ScriptedDriver: InputDriver, @unchecked Sendable {
    var trees: [Data]
    var sent: [Input] = []
    init(_ trees: [Data]) { self.trees = trees }
    func send(_ input: Input) throws { sent.append(input) }
    func uiTree(timeout: Double) throws -> Data { trees.count > 1 ? trees.removeFirst() : trees[0] }
}

@Test func actByRefFindsTheElementWhereItIsNow() throws {
    try withDirectory { dir in
        let before = tree([node("Button", "General", frame: (16, 300, 370, 52))])
        let moved = tree([node("StaticText", "Banner", frame: (16, 60, 370, 40)),
                          node("Button", "General", frame: (16, 400, 370, 52))])
        let after = tree([node("Button", "About", frame: (16, 200, 370, 52))], app: "Other")
        let driver = ScriptedDriver([before, before, moved, after])
        var loop = AgentLoop(udid: "U", driver: driver, cache: ScreenCache(directory: dir))
        loop.interval = 0.01
        #expect(try loop.screen().element(ref: "e1")?.label == "General")
        let text = try loop.observe { try loop.tap(ref: "e1") }
        guard case .tap(.point(let x, let y)) = driver.sent.first else { Issue.record("No tap"); return }
        #expect(x == 201 && y == 426)
        #expect(text.hasPrefix("Other · 402×874"))
        // Same pid, so no note; a different pid leads with one.
        driver.trees = [tree([node("Button", "Home")], app: " ").replacingPid(7)]
        #expect(try loop.observe { try loop.screen() }.hasPrefix("note: Other (pid 42) is no longer in front"))
        #expect(throws: LeanSimError.self) { try loop.tap(ref: "e9") }
        driver.trees = [tree([])]
        do { _ = try loop.tap(ref: "e1"); Issue.record("Expected a stale ref") }
        catch LeanSimError.invalid(let message) { #expect(message.contains("no longer on screen")) }
    }
}

private extension Data {
    func replacingPid(_ pid: Int) -> Data {
        Data(String(decoding: self, as: UTF8.self).replacingOccurrences(of: "\"pid\":42", with: "\"pid\":\(pid)").utf8)
    }
}

@Test func aSheetHidesWhatIsUnderIt() throws {
    let main = node("Group", frame: (0, 0, 402, 874), children: [
        node("Button", "Behind", frame: (16, 300, 370, 52)),
        node("Button", "Above the sheet", frame: (16, 20, 100, 30)),
    ])
    let sheet = node("Group", frame: (0, 60, 402, 814), children: [node("Button", "Front", frame: (16, 300, 370, 52))])
    let overlay = node("Group", frame: (0, 0, 402, 874), children: [node("StaticText", "Toast", frame: (16, 700, 200, 30))])
    let data = tree([node("Group", frame: (0, 0, 402, 874), children: [main, sheet, overlay])])
    let screen = try Screen(axe: data)
    #expect(screen.elements.map(\.label) == ["Above the sheet", "Front", "Toast"])
    #expect(screen.elements.compactMap(\.ref) == ["e1", "e2"])
}

@Test func alertsAreReadAndAnsweredByLabel() throws {
    let alert = node("Sheet", frame: (40, 260, 320, 320), children: [
        node("StaticText", "Allow “Maps” to use your location?", frame: (60, 280, 280, 40)),
        node("StaticText", "Your location is used to show where you are.", frame: (60, 330, 280, 60)),
        node("Button", "Allow Once", frame: (52, 420, 296, 44)),
        node("Button", "Allow Once", frame: (52, 420, 296, 44)),
        node("Button", "Allow While Using App", frame: (52, 470, 296, 44)),
        node("Button", "Don’t Allow", frame: (52, 520, 296, 44)),
        node("Slider", "Horizontal scroll bar, 1 page", value: "0%", frame: (40, 560, 320, 30)),
        node("Slider", "Horizontal scroll bar, 1 page", value: "0%", frame: (40, 560, 320, 30)),
    ])
    let data = tree([alert], app: " ")
    let screen = try Screen(axe: data)
    #expect(screen.alerts == [Screen.Alert(title: "Allow “Maps” to use your location?",
                                           message: "Your location is used to show where you are.",
                                           buttons: ["Allow Once", "Allow While Using App", "Don’t Allow"])])
    #expect(screen.compact.contains("alert: \"Allow “Maps” to use your location?\" — \"Your location is used"))
    #expect(screen.elements.compactMap(\.ref) == ["e1", "e2", "e3"])

    try withDirectory { dir in
        let after = tree([node("Button", "Map")], app: "Maps")
        let driver = ScriptedDriver([data, data, after])
        var loop = AgentLoop(udid: "U", driver: driver, cache: ScreenCache(directory: dir))
        loop.interval = 0.01
        do { _ = try loop.alert(button: "allow"); Issue.record("Expected an ambiguous match") }
        catch LeanSimError.invalid(let message) { #expect(message.contains("e1 \"Allow Once\"")) }
        driver.trees = [data, data, after]
        let answered = try loop.alert(button: "while using")
        #expect(answered.alert?.buttons.count == 3)
        #expect(answered.screen.app == "Maps")
        guard case .tap(.point(200, 492)) = driver.sent.last else { Issue.record("Tapped \(driver.sent)"); return }
        driver.trees = [after]
        #expect(try loop.alert(wait: 0.05).alert == nil)
    }
}

@Test func settingsRowsKeepOneRefAndTargetTheSwitch() throws {
    // Reduced AXe fixture from Settings > Accessibility > Motion, iOS 27.2.
    let title = node("Button", "Reduce Motion", id: "REDUCE_MOTION", frame: (36, 150, 115, 20))
    let toggle = node("CheckBox", value: "0", frame: (305, 146, 63, 28))
    let row = node("CheckBox", "Reduce Motion", value: "0", id: "REDUCE_MOTION",
                   frame: (36, 146, 330, 28), children: [node("Group", children: [title, toggle])])
    let link = node("Button", "Motion", id: "MOTION_TITLE", frame: (16, 570, 370, 53), children: [
        node("Button", "Motion", id: "MOTION_TITLE", frame: (34, 583, 95, 28)),
        node("Button", "Details", id: "DETAILS", frame: (300, 583, 60, 28)),
    ])
    let fixture = tree([node("Group", children: [
        row, link, node("Button", "Motion", id: "MOTION_TITLE", frame: (16, 630, 370, 53)),
    ])], app: "Settings")
    let screen = try Screen(axe: fixture)
    #expect(screen.elements.map(\.label) == ["Reduce Motion", "Motion", "Details", "Motion"])
    let control = try #require(screen.element(ref: "e1"))
    #expect(control.role == "CheckBox" && control.value == "0")
    #expect(control.frame.x == 305)
    #expect(screen.element(ref: "e4")?.label == "Motion")
    try withDirectory { dir in
        let driver = ScriptedDriver([fixture])
        var loop = AgentLoop(udid: "U", driver: driver, cache: ScreenCache(directory: dir))
        loop.interval = 0.01
        _ = try loop.screen()
        _ = try loop.tap(ref: "e1")
        guard case .tap(.checkBox(337, 160)) = driver.sent.first else {
            Issue.record("Expected a press on the switch")
            return
        }
    }
}

@Test func tapByLabelResolvesOnTheScreen() throws {
    // An app's onboarding: AXe matches the button and its own text, so its --label tap fails.
    let onboarding = tree([
        node("StaticText", "Os exemplos ficam na tela inicial.", frame: (16, 500, 370, 40)),
        node("Button", "Começar com exemplos", frame: (16, 560, 370, 52), children: [
            node("StaticText", "Começar com exemplos", frame: (120, 572, 160, 28)),
        ]),
        node("Button", "Abrir os ajustes do app", frame: (16, 760, 370, 52)),
        node("Button", "Etapa 1 de 3", frame: (150, 700, 20, 20)),
        node("Button", "Etapa 2 de 3", frame: (180, 700, 20, 20)),
        node("Button", "Off", frame: (16, 820, 100, 40), enabled: false),
    ])
    let screen = try Screen(axe: onboarding)
    #expect(try screen.element(label: "Começar com exemplos").ref == "e1")
    #expect(try screen.element(label: "começar com EXEMPLOS").ref == "e1")   // case
    #expect(try screen.element(label: "comecar com exemplos").ref == "e1")   // diacritics
    #expect(try screen.element(label: "ajustes do app").ref == "e2")       // the only one containing it
    #expect(try screen.element(label: "Os exemplos ficam na tela inicial.").ref == nil)  // text, last
    do { _ = try screen.element(label: "Etapa"); Issue.record("Expected ambiguity") }
    catch LeanSimError.invalid(let message) { #expect(message.contains("e3") && message.contains("e4")) }
    #expect(throws: LeanSimError.self) { try screen.element(label: "Nope") }

    try withDirectory { dir in
        let driver = ScriptedDriver([onboarding])
        var loop = AgentLoop(udid: "U", driver: driver, cache: ScreenCache(directory: dir))
        loop.interval = 0.01
        _ = try loop.tap(label: "Começar com exemplos")
        guard case .tap(.point(let x, let y)) = driver.sent.first else { Issue.record("No tap"); return }
        #expect(x == 201 && y == 586)
        #expect(throws: LeanSimError.self) { try loop.tap(label: "Off") }
        #expect(driver.sent.count == 1)
    }
}
