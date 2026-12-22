import Darwin
import Foundation
import os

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

/// What the screen should show once an action has worked. Two equal snapshots can both be
/// the old screen; an expectation keeps waiting for the new one.
public struct ScreenExpectation: Sendable {
    let text, id: String?
    let timeout: Double

    /// Text in a label or value (ignoring case), or an exact accessibility id.
    public init(text: String? = nil, id: String? = nil, timeout: Double = 10) throws {
        guard (text == nil) != (id == nil), !(text ?? id ?? "").isEmpty, timeout.isFinite, timeout > 0 else {
            throw LeanSimError.invalid("Expect text or an id, with a positive timeout in seconds.")
        }
        self.text = text
        self.id = id
        self.timeout = timeout
    }

    func matches(_ screen: Screen) -> Bool {
        screen.elements.contains { element in
            if let id { return element.id == id }
            return [element.label, element.value].contains { $0?.localizedCaseInsensitiveContains(text ?? "") == true }
        }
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
    /// How long a tap waits for a moving target, such as a row in a list still scrolling.
    var steadyTimeout = 5.0
    /// Per-read ceiling. Settling also caps the first read by the remaining budget.
    var readTimeout = 15.0
    /// Apps this loop replaced by relaunching them: their exit is no crash.
    private let relaunched = OSAllocatedUnfairLock(initialState: Set<Int>())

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

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// One snapshot, within what is left until `deadline`.
    func read(until deadline: Double = .infinity) throws -> Screen {
        let budget = min(readTimeout, deadline - now)
        guard budget > 0 else { throw LeanSimError.timedOut(tool: "screen", stderr: "") }
        return try Screen(tree: driver.uiTreeObject(timeout: budget))
    }

    /// One snapshot, with any view of another process that is on it.
    private func look() throws -> Screen { try driver.addingRemoteView(to: read()) }

    /// The element `find` picks on `first`, once it stops moving: a tap sent while a list
    /// scrolls lands where the element was, and one not there yet may be about to appear.
    /// No wait if it is where the last settled screen had it.
    private func steady(_ first: Screen, _ find: (Screen) throws -> Screen.Element) throws -> Screen.Element {
        var screen = first
        var found = Result { try find(first) }
        if case .success(let element) = found,
           element.isRemote || cache.load(udid)?.element(key: element.key)?.frame == element.frame { return element }
        // Another process's view does not scroll in this tree, so there is nothing to wait for.
        guard !first.hasRemoteView else { return try found.get() }
        let deadline = now + steadyTimeout
        while now < deadline {
            pause(until: deadline)
            let next = try read()
            let same: Bool
            let again = Result { try find(next) }
            switch (found, again) {
            case (.success(let a), .success(let b)): same = a.frame == b.frame
            case (.failure, .failure): same = next.elements == screen.elements
            default: same = false
            }
            (screen, found) = (next, again)
            if same { break }
        }
        return try found.get()
    }

    private func pause(until deadline: Double) {
        Thread.sleep(forTimeInterval: max(0, min(interval, deadline - now)))
    }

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
            if !relaunched.withLock({ $0.contains(pid) }), kill(pid_t(pid), 0) != 0, let crash = crashes(pid, started.addingTimeInterval(-5)) {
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
        let deadline = now + wait
        var current = try beforeInput { try read() }
        var warning: String?
        while current.alerts.isEmpty && now < deadline {
            pause(until: deadline)
            guard now < deadline else { break }
            do { current = try beforeInput(passingTimeouts: true) { try read(until: deadline) } }
            catch LeanSimError.timedOut {
                warning = "The last check for an alert ran out of time; this is the screen before it."
                break
            }
        }
        try beforeInput { try cache.save(current, udid: udid) }
        current.warning = warning
        guard let alert = current.alerts.last else { return (nil, current) }
        guard let button else { return (alert, current) }
        let buttons = current.elements.filter { $0.ref != nil && $0.role == "Button" && alert.buttons.contains($0.label ?? "") }
        let target = buttons.first { $0.ref == button }
            ?? buttons.first { $0.label == button }
            ?? { () -> Screen.Element? in
                let matches = buttons.filter { $0.label?.localizedCaseInsensitiveContains(button) == true }
                return matches.count == 1 ? matches[0] : nil
            }()
        guard let target else {
            throw LeanSimError.invalid("No single alert button matches \"\(button)\". Buttons: "
                + buttons.map { "\($0.ref!) \"\($0.label ?? "")\"" }.joined(separator: ", "))
        }
        guard target.enabled else { throw LeanSimError.invalid("\(target.ref ?? button) is disabled.") }
        // Resolved on the screen just read, so there is no need to locate it again.
        return (alert, try tap(target))
    }

    /// The current screen, once it stops changing and shows what is expected. When time runs
    /// out first, the last screen read, with a `warning`.
    public func screen(expecting: ScreenExpectation? = nil) throws -> Screen {
        try settle(from: nil, expecting: expecting)
    }

    /// `first` is a snapshot taken just now, used as the first sample.
    func settle(from first: Screen?, expecting: ScreenExpectation? = nil) throws -> Screen {
        let budget = expecting?.timeout ?? settleTimeout
        let deadline = now + budget
        var last = try first ?? read(until: deadline)
        var stable = false
        var met = expecting?.matches(last) ?? true
        while !(stable && met) {
            pause(until: deadline)
            guard now < deadline else { break }
            let next: Screen
            do { next = try read(until: deadline) }
            catch LeanSimError.timedOut { stable = false; break }
            stable = next == last
            last = next
            met = expecting?.matches(last) ?? true
            // What is expected may be in another process's view, which the tree leaves out.
            if stable, !met, let expecting {
                let full = driver.addingRemoteView(to: last)
                if expecting.matches(full) {
                    try cache.save(full, udid: udid)
                    return full
                }
            }
        }
        last = driver.addingRemoteView(to: last)
        if let expecting, !met { met = expecting.matches(last) }
        try cache.save(last, udid: udid)
        let seconds = String(format: "%g", budget)
        if let expecting, !met {
            last.warning = "\"\(expecting.text ?? expecting.id ?? "")\" did not appear within \(seconds) s."
        } else if !stable, last.warning == nil {
            last.warning = "Not confirmed settled within \(seconds) s; this is the last screen read."
        }
        return last
    }

    /// Runs what precedes an input, marking a failure as "not sent". Messages meant for the
    /// agent (`LeanSimError.invalid`) pass through.
    private func beforeInput<T>(passingTimeouts: Bool = false, _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch LeanSimError.invalid(let message) { throw LeanSimError.invalid(message) }
        catch {
            if passingTimeouts, case LeanSimError.timedOut = error { throw error }
            throw InputError.notSent(error.localizedDescription)
        }
    }

    /// Reads the screen after an action that went through, saying so if that fails.
    private func afterInput(_ prefix: String = "", _ body: () throws -> Screen) throws -> Screen {
        do { return try body() }
        catch { throw InputError.sent(prefix + error.localizedDescription) }
    }

    /// The element a ref named on the last screen, where it is now.
    public func locate(_ ref: String) throws -> Screen.Element {
        guard let previous = cache.load(udid) else {
            throw LeanSimError.invalid("No screen read yet for this device. Call screen first.")
        }
        guard let wanted = previous.element(ref: ref) else {
            throw LeanSimError.invalid("\(ref) is not on the last screen (refs e1–e\(previous.elements.compactMap(\.ref).count)).")
        }
        var current = try wanted.isRemote ? look() : read()
        do {
            return try steady(current) { screen in
                current = screen
                guard let element = screen.element(key: wanted.key) else { throw LeanSimError.invalid("Not found.") }
                return element
            }
        } catch LeanSimError.invalid {
            if !current.hasRemoteView { current = driver.addingRemoteView(to: current) }
            try cache.save(current, udid: udid)
            throw LeanSimError.invalid("\(ref) (\(Screen.word(wanted.role)) \"\(wanted.label ?? "")\") is no longer on screen. "
                + "Current screen:\n\(current.compact)")
        }
    }

    /// `hold` makes it a long press of that many seconds.
    public func tap(ref: String, hold: Double? = nil, expecting: ScreenExpectation? = nil) throws -> Screen {
        let element = try beforeInput { try locate(ref) }
        guard element.enabled else { throw LeanSimError.invalid("\(ref) is disabled.") }
        return try tap(element, hold: hold, expecting: expecting)
    }

    /// Taps the element labelled `label` on the current screen, resolved the way the screen
    /// lists it rather than by AXe, which also counts a control's inner text and hidden layers.
    public func tap(label: String, hold: Double? = nil, expecting: ScreenExpectation? = nil) throws -> Screen {
        let element = try beforeInput {
            var current = try look()
            // Whatever happens, refs in the error or for the next call are those of this screen.
            defer { try? cache.save(current, udid: udid) }
            return try steady(current) { screen in
                current = screen
                return try screen.element(label: label)
            }
        }
        guard element.enabled else {
            throw LeanSimError.invalid("\(element.ref ?? "\"\(label)\"") (\(Screen.word(element.role)) \"\(element.label ?? "")\") is disabled.")
        }
        return try tap(element, hold: hold, expecting: expecting)
    }

    func tap(_ element: Screen.Element, hold: Double? = nil, expecting: ScreenExpectation? = nil) throws -> Screen {
        let (x, y) = element.frame.center
        // A brief press registers on Settings switches that ignore AXe's default tap.
        let target: TapTarget = element.role == "CheckBox" ? .checkBox(x.rounded(), y.rounded()) : .point(x.rounded(), y.rounded())
        return try perform(hold.map { .press(target, seconds: $0) } ?? .tap(target), expecting: expecting)
    }

    /// Types into the focused field, or into `ref` after tapping it.
    public func type(_ text: String, ref: String? = nil, expecting: ScreenExpectation? = nil) throws -> Screen {
        if let ref {
            let element = try beforeInput { try locate(ref) }
            let (x, y) = element.frame.center
            try driver.deliver(.tap(.point(x.rounded(), y.rounded())))
            Thread.sleep(forTimeInterval: 0.5)
        }
        do { try driver.deliver(.type(text)) }
        catch InputError.notSent(let detail) where ref != nil {
            throw InputError.notSent("The field was tapped, but no text was typed. \(detail)")
        }
        return try afterInput { try screen(expecting: expecting) }
    }

    /// Waits up to `timeout` for `pid`'s app to be the one on screen, then for it to settle.
    public func screen(showing pid: Int, timeout: Double = 15) throws -> Screen {
        let deadline = now + timeout
        while now < deadline {
            // An alert covers the app; waiting longer will not bring it to the front.
            if let current = try? read(until: deadline), current.pid == pid || !current.alerts.isEmpty {
                return try settle(from: current)
            }
            pause(until: deadline)
        }
        var last = try screen()
        if last.pid != pid && last.alerts.isEmpty {
            last.warning = ["The app (pid \(pid)) did not come to the front within \(String(format: "%g", timeout)) s.", last.warning]
                .compactMap { $0 }.joined(separator: " ")
        }
        return last
    }

    /// Launches an app and returns simctl's "bundle: pid" line and the app's settled first screen.
    public func launch(_ sim: Simulator, bundle: String, args: [String] = [],
                       env: [String: String] = [:]) throws -> (launched: String, screen: Screen) {
        // Launching terminates a running copy. One already dead before this may have crashed.
        let running = LaunchRecord.load(udid: udid, bundle: bundle).map(\.pid).flatMap { kill(pid_t($0), 0) == 0 ? $0 : nil }
        let output = try sim.launch(bundle: bundle, args: args, env: env)
        if let running { relaunched.withLock { _ = $0.insert(running) } }
        let pid = output.split(separator: " ").last.flatMap { Int($0) }
        return (output, try afterInput("Launched \(output). ") {
            if let pid { try screen(showing: pid) } else { try screen() }
        })
    }

    /// Any other input, then the settled screen.
    public func perform(_ input: Input, expecting: ScreenExpectation? = nil) throws -> Screen {
        try driver.deliver(input)
        return try afterInput { try screen(expecting: expecting) }
    }
}
