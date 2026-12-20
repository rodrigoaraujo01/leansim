import Darwin
import Foundation

/// The last screen each device showed an agent, so a ref from `screen` can be acted on
/// by a later call, from the CLI or the MCP server alike.
public struct ScreenCache: Sendable {
    public let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory ?? PoolStore().directory.appendingPathComponent("screens")
    }

    func file(_ udid: String) -> URL { directory.appendingPathComponent("\(udid).json") }

    public func load(_ udid: String) -> Screen? {
        guard let data = try? Data(contentsOf: file(udid)) else { return nil }
        return try? JSONDecoder().decode(Screen.self, from: data)
    }

    public func save(_ screen: Screen, udid: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(screen).write(to: file(udid), options: .atomic)
    }
}

/// One device driven the way an agent drives it: look, act by ref, get the settled screen back.
public struct AgentLoop: Sendable {
    public let udid: String
    let driver: any InputDriver
    let cache: ScreenCache
    /// Seconds between the snapshots compared to decide the screen has settled.
    var interval = 0.3
    var settleTimeout = 4.0

    public init(udid: String, driver: any InputDriver, cache: ScreenCache = ScreenCache()) {
        self.udid = udid
        self.driver = driver
        self.cache = cache
    }

    /// Also reports crashes of the app in front, from this simulator's crash reports.
    public init(simulator: Simulator, driver: any InputDriver, cache: ScreenCache = ScreenCache()) {
        self.init(udid: simulator.udid, driver: driver, cache: cache)
        crashes = { pid, after in
            for _ in 0..<6 {
                if let report = try? simulator.latestCrash(pid: pid, after: after) { return report }
                Thread.sleep(forTimeInterval: 0.5)
            }
            return nil
        }
    }

    func read() throws -> Screen { try Screen(axe: driver.uiTree(timeout: 15)) }

    /// The settled screen as text, led by a note when the app in front changed since the
    /// last read (a crash or an app switch would otherwise go unnoticed).
    public func observe(_ action: () throws -> Screen) throws -> String {
        let before = cache.load(udid)
        let started = Date()
        let screen = try action()
        var text = screen.compact
        // A system alert is drawn by SpringBoard: the app is still there underneath.
        if let before, before.pid != screen.pid, screen.alerts.isEmpty, let pid = before.pid {
            let name = "\(before.app ?? "?") (pid \(pid))"
            if kill(pid_t(pid), 0) != 0, let crash = crashes(pid, started.addingTimeInterval(-5)) {
                text = "note: \(name) crashed: \(crash.exception)\(crash.message.map { " — \($0)" } ?? ""). Call crash_report.\n" + text
            } else {
                text = "note: \(name) is no longer in front\n" + text
            }
        }
        return text
    }

    /// Looks up a crash report for a pid that just exited; ReportCrash takes a moment to write it.
    var crashes: @Sendable (Int, Date) -> CrashReport? = { _, _ in nil }

    /// The alert on screen, waiting up to `wait` seconds for one, then answers it when
    /// `button` is given: a ref, or a label (exact, else the only one containing it, ignoring case).
    public func alert(button: String? = nil, wait: Double = 0) throws -> (alert: Screen.Alert?, screen: Screen) {
        let deadline = ProcessInfo.processInfo.systemUptime + wait
        var current = try read()
        while current.alerts.isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: interval)
            current = try read()
        }
        try cache.save(current, udid: udid)
        guard let alert = current.alerts.last else { return (nil, current) }
        guard let button else { return (alert, current) }
        let buttons = current.elements.filter { $0.ref != nil && $0.role == "Button" && alert.buttons.contains($0.label ?? "") }
        let target = buttons.first { $0.ref == button }
            ?? buttons.first { $0.label == button }
            ?? { () -> Screen.Element? in
                let matches = buttons.filter { $0.label?.localizedCaseInsensitiveContains(button) == true }
                return matches.count == 1 ? matches[0] : nil
            }()
        guard let target, let ref = target.ref else {
            throw LeanSimError.invalid("No single alert button matches \"\(button)\". Buttons: "
                + buttons.map { "\($0.ref!) \"\($0.label ?? "")\"" }.joined(separator: ", "))
        }
        return (alert, try tap(ref: ref))
    }

    /// The current screen, once it stops changing (or after the settle timeout).
    public func screen() throws -> Screen {
        let deadline = ProcessInfo.processInfo.systemUptime + settleTimeout
        var last = try read()
        while ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: interval)
            let next = try read()
            if next == last { break }
            last = next
        }
        try cache.save(last, udid: udid)
        return last
    }

    /// The element a ref named on the last screen, where it is now.
    public func locate(_ ref: String) throws -> Screen.Element {
        guard let previous = cache.load(udid) else {
            throw LeanSimError.invalid("No screen read yet for this device. Call screen first.")
        }
        guard let wanted = previous.element(ref: ref) else {
            throw LeanSimError.invalid("\(ref) is not on the last screen (refs e1–e\(previous.elements.compactMap(\.ref).count)).")
        }
        let now = try read()
        guard let element = now.element(key: wanted.key) else {
            try cache.save(now, udid: udid)
            throw LeanSimError.invalid("\(ref) (\(Screen.word(wanted.role)) \"\(wanted.label ?? "")\") is no longer on screen. "
                + "Current screen:\n\(now.compact)")
        }
        return element
    }

    public func tap(ref: String) throws -> Screen {
        let element = try locate(ref)
        guard element.enabled else { throw LeanSimError.invalid("\(ref) is disabled.") }
        return try tap(element)
    }

    /// Taps the element labelled `label` on the current screen, resolved the way the screen
    /// lists it rather than by AXe, which also counts a control's inner text and hidden layers.
    public func tap(label: String) throws -> Screen {
        let now = try read()
        try cache.save(now, udid: udid)
        let element = try now.element(label: label)
        guard element.enabled else {
            throw LeanSimError.invalid("\(element.ref ?? "\"\(label)\"") (\(Screen.word(element.role)) \"\(element.label ?? "")\") is disabled.")
        }
        return try tap(element)
    }

    func tap(_ element: Screen.Element) throws -> Screen {
        let (x, y) = element.frame.center
        // A brief press registers on Settings switches that ignore AXe's default tap.
        let target: TapTarget = element.role == "CheckBox" ? .checkBox(x.rounded(), y.rounded()) : .point(x.rounded(), y.rounded())
        try driver.send(.tap(target))
        return try screen()
    }

    /// Types into the focused field, or into `ref` after tapping it.
    public func type(_ text: String, ref: String? = nil) throws -> Screen {
        if let ref {
            let element = try locate(ref)
            let (x, y) = element.frame.center
            try driver.send(.tap(.point(x.rounded(), y.rounded())))
            Thread.sleep(forTimeInterval: 0.5)
        }
        try driver.send(.type(text))
        return try screen()
    }

    /// Waits up to `timeout` for `pid`'s app to be the one on screen, then for it to settle.
    public func screen(showing pid: Int, timeout: Double = 15) throws -> Screen {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            // An alert covers the app; waiting longer will not bring it to the front.
            if let now = try? read(), now.pid == pid || !now.alerts.isEmpty { break }
            Thread.sleep(forTimeInterval: interval)
        }
        return try screen()
    }

    /// Launches an app and returns simctl's "bundle: pid" line and the app's settled first screen.
    public func launch(_ sim: Simulator, bundle: String, args: [String] = [],
                       env: [String: String] = [:]) throws -> (launched: String, screen: Screen) {
        let output = try sim.launch(bundle: bundle, args: args, env: env)
        guard let pid = output.split(separator: " ").last.flatMap({ Int($0) }) else { return (output, try screen()) }
        return (output, try screen(showing: pid))
    }

    /// Any other input, then the settled screen.
    public func perform(_ input: Input) throws -> Screen {
        try driver.send(input)
        return try screen()
    }
}
