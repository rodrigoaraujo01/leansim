import Darwin
import Foundation

/// The topmost element at a point, or nil when nothing answers there.
public typealias HitTest = (Double, Double) throws -> [String: Any]?

/// A view that another process draws in front of, or inside, the app on screen: the Health
/// permission sheet, a widget's settings, the photo picker, the share sheet, a web page.
///
/// The accessibility tree of the app in front leaves these out without a trace, so the screen
/// looks normal while taps land elsewhere. Asking what is at one point does find them. A probe
/// of a few points tells whether there is one, and only then is it read, point by point.
enum RemoteView {
    typealias Node = [String: Any]

    enum Finding {
        case none
        /// Nothing answers at any probed point, as under a view that cannot be read at all.
        case unreadable
        case view(Screen, cover: Screen.Frame)
    }

    /// Points between samples. Controls are at least 44 points high, and text about 20.
    static let step = 22.0

    static func find(over screen: Screen, deadline: Double, interval: Double = 0.3, hit: HitTest) throws -> Finding {
        let width = screen.width, height = screen.height
        guard width > 0, height > 0, !screen.owners.isEmpty else { return .none }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        func remotePid(_ node: Node?) -> Int? {
            (node?["pid"] as? Int).flatMap { screen.owners.contains($0) ? nil : $0 }
        }
        // The keyboard answers at no point, slowly, and covers the lower part of the screen.
        var start: (y: Double, node: Node, pid: Int)?
        var answered = false
        for fraction in screen.keyboard ? [0.5, 0.3] : [0.5, 0.3, 0.8] {
            guard let node = try hit(width / 2, height * fraction) else { continue }
            answered = true
            if let pid = remotePid(node) { start = (height * fraction, node, pid); break }
        }
        guard var start else { return answered ? .none : .unreadable }

        // A sheet slides in: wait until the same thing stays at the same point.
        while now() < deadline {
            Thread.sleep(forTimeInterval: interval)
            guard let node = try hit(width / 2, start.y), remotePid(node) == start.pid else { return .none }
            let same = signature(node) == signature(start.node)
            start.node = node
            if same { break }
        }

        var hits: [(x: Double, y: Double, node: Node)] = [(width / 2, start.y, start.node)]
        func sample(_ x: Double, _ y: Double) throws -> Bool {
            guard now() < deadline, let node = try hit(x, y), remotePid(node) == start.pid else { return false }
            hits.append((x, y, node))
            return true
        }
        var top = start.y, bottom = start.y
        // Go on past one point without an answer: it can fall between two elements.
        func walk(_ from: Double, by step: Double) throws -> Double {
            var last = from
            while case let next = last + step, next > 0, next < height {
                if try sample(width / 2, next) { last = next; continue }
                guard next + step > 0, next + step < height, try sample(width / 2, next + step) else { break }
                last = next + step
            }
            return last
        }
        bottom = try walk(bottom, by: step)
        top = try walk(top, by: -step)
        // Beside narrow elements there may be others: a toolbar's corners, a grid's columns.
        let center = hits
        for x in [0.12, 0.33, 0.67, 0.88].map({ $0 * width }) {
            for (index, row) in center.sorted(by: { $0.y < $1.y }).enumerated() where index % 2 == 0 {
                let spans = isLeaf(row.node) && frame(row.node).map { $0.x <= x && x <= $0.x + $0.width } == true
                if !spans { _ = try sample(x, row.y) }
            }
        }

        let (dx, dy) = offset(of: hits)
        let roots = distinct(hits.map(\.node)).map { shifted($0, dx, dy) }.sorted {
            let a = frame($0), b = frame($1)
            return (a?.y ?? 0, a?.x ?? 0) < (b?.y ?? 0, b?.x ?? 0)
        }
        // "Window" is not a wrapper to look through, so the pieces are not taken for layers.
        let window: Node = ["type": "Window", "children": roots]
        let view = try Screen(tree: [["type": "Application", "pid": start.pid, "AXLabel": screen.app ?? "",
                                      "frame": ["x": 0.0, "y": 0.0, "width": width, "height": height],
                                      "children": [window]] as Node])
        let spans = roots.compactMap(frame).filter { $0.width > 0 }
        let left = max(0, spans.map(\.x).min() ?? 0), right = min(width, spans.map { $0.x + $0.width }.max() ?? width)
        return .view(view, cover: Screen.Frame(x: left, y: max(0, top - step), width: max(0, right - left),
                                               height: min(height, bottom + step) - max(0, top - step)))
    }

    static func label(_ node: Node) -> String? { node["AXLabel"] as? String }

    static func frame(_ node: Node) -> Screen.Frame? {
        guard let f = node["frame"] as? Node, let x = f["x"] as? Double, let y = f["y"] as? Double,
              let w = f["width"] as? Double, let h = f["height"] as? Double else { return nil }
        return Screen.Frame(x: x, y: y, width: w, height: h)
    }

    private static func children(_ node: Node) -> [Node] { node["children"] as? [Node] ?? [] }
    private static func isLeaf(_ node: Node) -> Bool { children(node).isEmpty }

    private static func signature(_ node: Node) -> String {
        let f = frame(node).map { "\(Int($0.x.rounded())),\(Int($0.y.rounded())),\(Int($0.width.rounded())),\(Int($0.height.rounded()))" }
        return [node["type"] as? String, label(node), node["AXUniqueId"] as? String, f].map { $0 ?? "" }.joined(separator: "|")
    }

    /// Samples overlap: a container brings all it holds, and a tall element is hit repeatedly.
    private static func distinct(_ nodes: [Node]) -> [Node] {
        func size(_ node: Node) -> Int { children(node).reduce(1) { $0 + size($1) } }
        var seen = Set<String>()
        func add(_ node: Node) { seen.insert(signature(node)); children(node).forEach(add) }
        return nodes.map { ($0, size($0)) }.sorted { $0.1 > $1.1 }.compactMap { node, _ in
            guard !seen.contains(signature(node)) else { return nil }
            add(node)
            return node
        }
    }

    /// Some views report frames relative to themselves, not the screen. Each sampled point lies
    /// inside the element found there, which bounds how far off its frame is. A point in a gap
    /// can answer with a neighbor, so no offset explains every sample. The one most agree on
    /// is used if it explains clearly more of them than the frames as they are.
    static func offset(of hits: [(x: Double, y: Double, node: Node)]) -> (Double, Double) {
        func estimate(_ bounds: [(low: Double, high: Double)]) -> Double {
            func agrees(_ bound: (low: Double, high: Double), _ offset: Double) -> Bool { bound.low <= offset && offset <= bound.high }
            func agreeing(_ offset: Double) -> Int { bounds.count { agrees($0, offset) } }
            // The best stretch starts at some sample's lower bound.
            let best = bounds.map { ($0.low, agreeing($0.low)) }.max { $0.1 < $1.1 }
            // A tall container agrees with both, which says nothing about either.
            guard let best else { return 0 }
            let telling = bounds.count { !(agrees($0, 0) && agrees($0, best.0)) }
            guard best.1 - agreeing(0) >= max(2, telling / 4) else { return 0 }
            let end = bounds.filter { $0.low <= best.0 && best.0 <= $0.high }.map(\.high).min() ?? best.0
            return (best.0 + end) / 2
        }
        let framed = hits.compactMap { hit in frame(hit.node).map { (hit.x, hit.y, $0) } }
            .filter { $0.2.width > 0 && $0.2.height > 0 }
        return (estimate(framed.map { ($0.0 - $0.2.x - $0.2.width, $0.0 - $0.2.x) }),
                estimate(framed.map { ($0.1 - $0.2.y - $0.2.height, $0.1 - $0.2.y) }))
    }

    private static func shifted(_ node: Node, _ dx: Double, _ dy: Double) -> Node {
        guard dx != 0 || dy != 0 else { return node }
        var node = node
        if let f = frame(node) { node["frame"] = ["x": f.x + dx, "y": f.y + dy, "width": f.width, "height": f.height] }
        node["children"] = children(node).map { shifted($0, dx, dy) }
        return node
    }
}

extension InputDriver {
    /// The screen with any view of another process on or in it. One that cannot be read leaves a warning.
    func addingRemoteView(to screen: Screen, timeout: Double = 5) -> Screen {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var result = screen
        do {
            let found = try withHitTest { hit -> Screen? in
                switch try RemoteView.find(over: screen, deadline: deadline, hit: hit) {
                case .none: return nil
                case .unreadable:
                    var unread = screen
                    unread.warning = "Nothing answers in the middle of the screen: a system view that cannot be read may cover it. Check a screenshot."
                    return unread
                case .view(let view, let cover):
                    // Outside the view, the app is either still usable (around a web page) or
                    // blocked (behind a sheet). One of its own controls tells which.
                    let outside = screen.elements.first { element in
                        let (x, y) = element.frame.center
                        return element.ref != nil && !cover.contains(x, y)
                    }
                    var usable = false
                    if let outside {
                        let (x, y) = outside.frame.center
                        if let node = try hit(x, y), let pid = node["pid"] as? Int, screen.owners.contains(pid) {
                            usable = RemoteView.label(node) == outside.label
                        }
                    }
                    return screen.adding(view, cover: cover, keepingOutside: usable)
                }
            }
            if let found = found ?? nil { result = found }
        } catch {
            result.warning = "Could not check for system views on top of this screen. \(error.localizedDescription)"
        }
        return result
    }
}

/// One `axe serve` process: a hit test takes about 10 ms there, against 100 ms for a process each.
final class AXeSession {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private var buffer = Data()

    init(_ command: Command, udid: String) throws {
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = ["serve", "--udid", udid]
        process.environment = command.environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A session that dies must fail the write, not kill this process.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        do { _ = try reply() } catch {
            close()
            throw LeanSimError.invalid("axe serve did not start. Update AXe: brew upgrade axe.")
        }
    }

    func hit(_ x: Double, _ y: Double) throws -> [String: Any]? {
        try input.fileHandleForWriting.write(contentsOf: Data("describe-ui --point \(Int(x.rounded())),\(Int(y.rounded()))\n".utf8))
        guard let reply = try JSONSerialization.jsonObject(with: reply()) as? [String: Any] else {
            throw LeanSimError.malformed(tool: "axe serve", reason: "Expected an object", stderr: "")
        }
        if let error = reply["error"] as? [String: Any] {
            let message = error["message"] as? String ?? ""
            guard message.contains("No translation object") else {
                throw LeanSimError.command(tool: "axe serve", status: 1, stderr: message)
            }
            return nil
        }
        return (reply["data"] as? [String: Any])?["result"] as? [String: Any]
    }

    private func reply(timeout: Double = 5) throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let descriptor = output.fileHandleForReading.fileDescriptor
        while true {
            if let end = buffer.firstIndex(of: 10) {
                defer { buffer = Data(buffer[(end + 1)...]) }
                return Data(buffer[..<end])
            }
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0, poll(&ready, 1, Int32(left * 1000)) > 0 else { throw LeanSimError.timedOut(tool: "axe serve", stderr: "") }
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else { throw LeanSimError.malformed(tool: "axe serve", reason: "It ended early", stderr: "") }
            buffer.append(data)
        }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

extension AXe {
    public func withHitTest<T>(_ body: (HitTest) throws -> T) throws -> T? {
        let session = try AXeSession(command, udid: udid)
        defer { session.close() }
        return try body(session.hit)
    }
}
