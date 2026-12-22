import Foundation

/// The screen as an agent needs it: one line per element that can be acted on or read,
/// with a short ref to act by. A raw AXe tree is 240–310 KB for a typical screen;
/// this is a few hundred bytes.
public struct Screen: Codable, Sendable, Equatable {
    public struct Frame: Codable, Sendable, Equatable {
        public let x, y, width, height: Double
        public var center: (x: Double, y: Double) { (x + width / 2, y + height / 2) }
        func contains(_ px: Double, _ py: Double) -> Bool { px >= x && px <= x + width && py >= y && py <= y + height }
        func contains(_ other: Frame) -> Bool {
            other.x >= x - 1 && other.y >= y - 1 && other.x + other.width <= x + width + 1
                && other.y + other.height <= y + height + 1
        }
    }

    public struct Element: Codable, Sendable, Equatable {
        /// `e1`, `e2`… for elements that can be acted on; nil for text.
        public let ref: String?
        public let role: String
        public let label: String?
        public let value: String?
        public let id: String?
        public fileprivate(set) var frame: Frame
        public let enabled: Bool
        /// Identifies the element across snapshots: role, label, id and occurrence.
        public let key: String
        var isRemote: Bool { key.hasPrefix(Screen.remotePrefix) }
    }

    public struct Alert: Codable, Sendable, Equatable {
        public let title: String?
        public let message: String?
        /// Button labels, in order; each is also an element with a ref.
        public let buttons: [String]
    }

    public let app: String?
    public let pid: Int?
    public let width, height: Double
    public let elements: [Element]
    /// System and app alerts on screen, outermost first.
    public let alerts: [Alert]
    public let keyboard: Bool
    /// Why this may not be the final screen (still changing, or not the one expected); nil when it settled.
    public internal(set) var warning: String?
    /// The processes whose elements the accessibility tree listed. Not part of the output.
    private(set) var owners: Set<Int> = []

    enum CodingKeys: String, CodingKey { case app, pid, width, height, elements, alerts, keyboard, warning }

    /// Marks the keys of elements read from another process's view (see `RemoteView`).
    static let remotePrefix = "remote|"

    static let actionable: Set<String> = [
        "Button", "RadioButton", "TextField", "SecureTextField", "SearchField", "TextArea", "Switch",
        "Toggle", "CheckBox", "Slider", "Link", "Cell", "Tab", "PopUpButton", "ComboBox", "Stepper",
        "Incrementor", "MenuItem", "MenuButton", "SegmentedControl", "Key", "DisclosureTriangle",
    ]
    static let readable: Set<String> = ["StaticText", "Heading", "Image", "GenericElement", "Alert", "ProgressIndicator"]
    static let fields: Set<String> = ["TextField", "SecureTextField", "SearchField", "TextArea"]

    /// Parses `axe describe-ui` output.
    public init(axe data: Data) throws {
        try self.init(tree: JSONSerialization.jsonObject(with: data))
    }

    /// Reads an already parsed `axe describe-ui` tree.
    init(tree: Any) throws {
        typealias Node = [String: Any]
        guard let roots = tree as? [Node] else {
            throw LeanSimError.malformed(tool: "axe describe-ui", reason: "Expected an array", stderr: "")
        }
        var pids = Set<Int>()
        func collectPids(_ node: Node) {
            if let pid = node["pid"] as? Int { pids.insert(pid) }
            (node["children"] as? [Node] ?? []).forEach(collectPids)
        }
        roots.forEach(collectPids)
        func frame(_ node: Node) -> Frame? {
            guard let f = node["frame"] as? [String: Any], let x = f["x"] as? Double, let y = f["y"] as? Double,
                  let w = f["width"] as? Double, let h = f["height"] as? Double else { return nil }
            return Frame(x: x, y: y, width: w, height: h)
        }
        func text(_ value: Any?) -> String? {
            switch value {
            case let s as String: s.isEmpty ? nil : s
            case let n as NSNumber: n.stringValue
            default: nil
            }
        }
        let application = roots.first { $0["type"] as? String == "Application" }
        let bounds = application.flatMap(frame) ?? Frame(x: 0, y: 0, width: 0, height: 0)
        var elements: [Element] = []
        var alerts: [Alert] = []
        // Scroll indicators come as sliders in identical pairs; a real slider is single.
        var sliderCounts: [String: Int] = [:]
        func countSliders(_ node: Node) {
            if node["type"] as? String == "Slider", let f = frame(node) {
                sliderCounts["\(text(node["AXLabel"]) ?? "")|\(f)", default: 0] += 1
            }
            (node["children"] as? [Node] ?? []).forEach(countSliders)
        }
        roots.forEach(countSliders)
        var keyboard = false
        var seen: [String: Int] = [:]
        var refs = 0
        var parentAction: Int?
        var emitted: [(frame: Frame, label: String)] = []

        func visit(_ node: Node, insideActionable: Bool) {
            let type = node["type"] as? String ?? ""
            guard ["Alert", "Dialog", "Sheet"].contains(type) || node["subrole"] as? String == "AXDialog" else {
                return visitNode(node, insideActionable: insideActionable)
            }
            let start = elements.count
            visitNode(node, insideActionable: insideActionable)
            let inside = elements[start...]
            let texts = inside.filter { $0.ref == nil }.compactMap(\.label)
            alerts.append(Alert(title: texts.first ?? text(node["AXLabel"]), message: texts.dropFirst().first,
                                buttons: inside.filter { $0.ref != nil && $0.role == "Button" }.compactMap(\.label)))
        }

        func visitNode(_ node: Node, insideActionable: Bool) {
            let type = node["type"] as? String ?? ""
            let label = text(node["AXLabel"])
            let value = text(node["AXValue"])
            let id = text(node["AXUniqueId"])
            let children = node["children"] as? [Node] ?? []
            // The keyboard is its own window of ~30 key buttons; agents type through `type`.
            if type == "Keyboard" || id?.hasPrefix("UIKeyboardLayout") == true || id == "SystemInputAssistantView" {
                keyboard = true
                return
            }
            guard let f = frame(node), f.width > 0, f.height > 0 else {
                children.forEach { visit($0, insideActionable: insideActionable) }
                return
            }
            let onScreen = bounds.width == 0 || (f.x < bounds.x + bounds.width && f.x + f.width > bounds.x
                && f.y < bounds.y + bounds.height && f.y + f.height > bounds.y)
            let isAction = Self.actionable.contains(type)
                || (label != nil && !(node["custom_actions"] as? [Any] ?? []).isEmpty)
            // Vertical scroll indicators show up as sliders, often twice.
            let indicator = type == "Slider"
                && ((f.width <= 32 && f.height > 4 * f.width) || sliderCounts["\(label ?? "")|\(f)", default: 0] > 1)
            // Text whose words an emitted element around it already carries adds nothing.
            let covered = label.map { l in emitted.contains { $0.frame.contains(f) && $0.label.contains(l) } } ?? false
            var emit = false
            if onScreen, !indicator, !insideActionable || isAction {
                if isAction {
                    // AXe reports some controls twice, with the same frame.
                    let twin = elements.contains { $0.ref != nil && $0.role == type && $0.label == label && $0.frame == f }
                    emit = !twin && !(covered && type == "Image") && (label != nil || value != nil || id != nil || Self.fields.contains(type))
                }
                else if Self.readable.contains(type), let label, !covered {
                    // A navigation title and a large title repeat each other.
                    let repeated = elements.contains { $0.ref == nil && $0.role == type && $0.label == label }
                    emit = !(type == "Image" && label == id) && !repeated
                }
            }
            // Settings exposes a row, its title button and sometimes a separate switch.
            // Only fold descendants of this control, so identical rows keep separate refs.
            if emit, let index = parentAction {
                let parent = elements[index]
                if type == "Button", id != nil, id == parent.id, label == parent.label,
                   parent.role == "Button" || parent.role == "CheckBox" {
                    emit = false
                } else if type == "CheckBox", label == nil, id == nil, parent.role == type,
                          parent.label != nil, value == parent.value {
                    elements[index].frame = f
                    emit = false
                }
            }
            let previous = parentAction
            defer { parentAction = previous }
            if emit {
                if isAction { parentAction = elements.count }
                let base = "\(type)|\(label ?? "")|\(id ?? "")"
                let n = seen[base, default: 0]
                seen[base] = n + 1
                var ref: String?
                if isAction { refs += 1; ref = "e\(refs)" }
                elements.append(Element(ref: ref, role: type, label: label, value: value, id: id, frame: f,
                                        enabled: node["enabled"] as? Bool ?? true, key: "\(base)|\(n)"))
                if let label { emitted.append((f, label)) }
            }
            // An actionable element's children are its parts: keep only nested controls.
            children.forEach { visit($0, insideActionable: insideActionable || (emit && isAction)) }
        }
        // Each top-level window of the app (the main view, then any sheet or full-screen
        // cover presented over it) is visited in order, and whatever a later window holding
        // controls covers is dropped: AXe reports the hidden layers too, and a tap there
        // lands on the window on top.
        // Wrappers with a single child sit above the windows: descend to where the tree branches.
        var windows: [Node] = application.map { $0["children"] as? [Node] ?? [] } ?? roots
        while windows.count == 1, let only = windows.first, only["AXLabel"] as? String == nil,
              let children = only["children"] as? [Node], !children.isEmpty, (only["type"] as? String) == "Group" {
            windows = children
        }
        var layers: [(start: Int, cover: Frame?)] = []
        for window in windows {
            let start = elements.count
            visit(window, insideActionable: false)
            // A layer covers what its own elements span, not its window's frame: the
            // keyboard's window is full-screen but only its bottom part is drawn.
            let own = elements[start...]
            var cover: Frame?
            if own.contains(where: { $0.ref != nil }) {
                let minX = own.map(\.frame.x).min()!, minY = own.map(\.frame.y).min()!
                let maxX = own.map { $0.frame.x + $0.frame.width }.max()!
                let maxY = own.map { $0.frame.y + $0.frame.height }.max()!
                cover = Frame(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
            layers.append((start, cover))
        }
        var hidden = Set<Int>()
        for (i, layer) in layers.enumerated() {
            let end = i + 1 < layers.count ? layers[i + 1].start : elements.count
            let covers = layers[(i + 1)...].compactMap(\.cover)
            for index in layer.start..<end {
                let (x, y) = elements[index].frame.center
                if covers.contains(where: { x >= $0.x && x <= $0.x + $0.width && y >= $0.y && y <= $0.y + $0.height }) {
                    hidden.insert(index)
                }
            }
        }
        if !hidden.isEmpty {
            var number = 0
            elements = elements.enumerated().filter { !hidden.contains($0.offset) }.map { _, e in
                guard e.ref != nil else { return e }
                number += 1
                return Element(ref: "e\(number)", role: e.role, label: e.label, value: e.value, id: e.id,
                               frame: e.frame, enabled: e.enabled, key: e.key)
            }
        }
        // SpringBoard's application element has a blank label.
        app = application.flatMap { text($0["AXLabel"])?.trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty ? nil : $0 } ?? (application == nil ? nil : "Home Screen")
        pid = application?["pid"] as? Int
        owners = pids
        width = bounds.width
        height = bounds.height
        self.elements = elements
        self.alerts = alerts
        self.keyboard = keyboard
    }

    /// This screen with another process's view on it: what the view covers is gone, and so is
    /// the rest unless `keepingOutside`. Refs number the app's elements first, then the view's.
    func adding(_ view: Screen, cover: Frame, keepingOutside: Bool) -> Screen {
        var refs = 0
        func numbered(_ e: Element, key: String) -> Element {
            if e.ref != nil { refs += 1 }
            return Element(ref: e.ref.map { _ in "e\(refs)" }, role: e.role, label: e.label, value: e.value, id: e.id,
                           frame: e.frame, enabled: e.enabled, key: key)
        }
        // The samples come in pieces, so put them in reading order and join what repeats: a
        // row and the switch in it are one control, named again by the row's own text.
        let actions = view.elements.filter { $0.ref != nil }
        let pieces = view.elements.filter { e in
            !actions.contains { a in
                a.label == e.label && a.key != e.key
                    && (e.ref == nil ? a.frame.contains(e.frame) : a.role == e.role && a.frame != e.frame && e.frame.contains(a.frame))
            }
        }.sorted {
            let a = $0.frame.center, b = $1.frame.center
            return ((a.y / 10).rounded(), a.x) < ((b.y / 10).rounded(), b.x)
        }
        let kept = keepingOutside ? elements.filter { !cover.contains($0.frame.center.x, $0.frame.center.y) } : []
        var result = Screen(self, elements: kept.map { numbered($0, key: $0.key) }
            + pieces.map { numbered($0, key: Self.remotePrefix + $0.key) }, alerts: alerts + view.alerts)
        result.owners = owners
        return result
    }

    private init(_ base: Screen, elements: [Element], alerts: [Alert]) {
        app = base.app
        pid = base.pid
        width = base.width
        height = base.height
        self.elements = elements
        self.alerts = alerts
        keyboard = base.keyboard
        warning = base.warning
    }

    var hasRemoteView: Bool { elements.contains { $0.isRemote } }

    /// One line per element, e.g. `e3 button "General" id=com.apple.settings.general`.
    public var compact: String {
        var lines = ["\(app ?? "Unknown app") · \(Int(width))×\(Int(height))\(keyboard ? " · keyboard up" : "")"]
        if let warning { lines.append("warning: \(warning)") }
        lines += alerts.map { alert in
            "alert: " + [alert.title, alert.message].compactMap { $0.map { "\"\(Self.clip($0))\"" } }.joined(separator: " — ")
                + (alert.buttons.isEmpty ? "" : " · answer with alert")
        }
        var remote = false
        for element in elements {
            if element.isRemote, !remote {
                remote = true
                lines.append("-- a view from another process, read point by point; small items may be missing --")
            }
            var line = (element.ref.map { $0.padding(toLength: 4, withPad: " ", startingAt: 0) } ?? "    ")
            line += Self.word(element.role)
            if let label = element.label { line += " \"\(Self.clip(label))\"" }
            if let value = element.value, value != element.label {
                line += element.role == "RadioButton" || element.role == "Tab"
                    ? (value == "1" ? " selected" : "") : " value=\"\(Self.clip(value))\""
            }
            if let id = element.id, id != element.label { line += " id=\(id)" }
            if !element.enabled { line += " disabled" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    static func word(_ role: String) -> String {
        switch role {
        case "StaticText": "text"
        case "RadioButton": "tab"
        case "GenericElement": "element"
        default: role.prefix(1).lowercased() + role.dropFirst()
        }
    }

    static func clip(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'")
        return flat.count > 80 ? String(flat.prefix(79)) + "…" : flat
    }

    public func element(ref: String) -> Element? { elements.first { $0.ref == ref } }

    /// The one element a label names: among elements with a ref, an exact match, then one
    /// equal ignoring case, then the only one containing it; failing those, text with that
    /// exact label. Several matches at the same spot count as one.
    public func element(label: String) throws -> Element {
        let actionable = elements.filter { $0.ref != nil }
        let tiers: [[Element]] = [
            actionable.filter { $0.label == label },
            actionable.filter { $0.label?.compare(label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame },
            actionable.filter { $0.label?.range(of: label, options: [.caseInsensitive, .diacriticInsensitive]) != nil },
            elements.filter { $0.ref == nil && $0.label == label },
        ]
        for matches in tiers where !matches.isEmpty {
            let first = matches[0]
            if matches.allSatisfy({ $0.frame.center == first.frame.center }) { return first }
            throw LeanSimError.invalid("\(matches.count) elements match \"\(label)\": "
                + matches.map { "\($0.ref ?? Self.word($0.role)) \"\(Self.clip($0.label ?? ""))\"" }.joined(separator: ", ")
                + ". Tap one by ref.")
        }
        throw LeanSimError.invalid("Nothing labelled \"\(label)\" on screen. Current screen:\n\(compact)")
    }
    public func element(key: String) -> Element? { elements.first { $0.key == key } }
}
