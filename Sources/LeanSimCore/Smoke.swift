import Foundation

public struct SmokeReport: Codable, Sendable {
    public struct Check: Codable, Sendable {
        public let name: String
        public let seconds: Double
        public let passed: Bool
        public let reason: String
    }

    public let checks: [Check]
    public let seconds: Double
    public var passed: Bool { checks.allSatisfy(\.passed) }

    public var summary: String {
        let lines = checks.map {
            "\($0.passed ? "PASS" : "FAIL") \($0.name) (\(String(format: "%.1f", $0.seconds))s) \($0.reason)"
        }
        return (lines + [String(format: "Total %.1fs", seconds)]).joined(separator: "\n")
    }
}

private typealias Node = [String: Any]

private func nodes(_ tree: Any) -> [Node] {
    if let roots = tree as? [Node] { return roots.flatMap(nodes) }
    guard let root = tree as? Node else { return [] }
    return [root] + (root["children"] as? [Node] ?? []).flatMap(nodes)
}

private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

extension Simulator {
    func prepareEnglish() throws -> Bool {
        let domain = ".GlobalPreferences"
        let languages = try? xcode.simctl(["spawn", udid, "defaults", "read", domain, "AppleLanguages"]).text
        let locale = try? xcode.simctl(["spawn", udid, "defaults", "read", domain, "AppleLocale"]).text
        // en-US is what `--locale en-US` writes; changing it to en would cost a reboot.
        if ["(en)", "(\"en-US\")"].contains(languages?.filter { !$0.isWhitespace }), locale == "en_US" { return false }
        try writeDefault(domain, "AppleLanguages", ["-array", "en"])
        try writeDefault(domain, "AppleLocale", ["-string", "en_US"])
        return true
    }

    public func smoke() throws -> SmokeReport {
        let start = uptime()
        let axe = try AXe(simulator: self)
        let booted = try xcode.listDevices(device: udid)[0].state == "Booted"
        return runSmoke(axe: axe, boot: !booted, configure: true, start: start)
    }

    func runSmoke(axe: AXe, boot: Bool, configure: Bool = false,
                  start: Double = ProcessInfo.processInfo.systemUptime) -> SmokeReport {
        var checks = [SmokeReport.Check]()
        @discardableResult
        func check(_ name: String, _ test: () throws -> String) -> Bool {
            let began = uptime()
            do {
                let reason = try test()
                checks.append(.init(name: name, seconds: uptime() - began, passed: true, reason: reason))
                return true
            } catch {
                checks.append(.init(name: name, seconds: uptime() - began, passed: false, reason: error.localizedDescription))
                return false
            }
        }
        func report() -> SmokeReport { SmokeReport(checks: checks, seconds: uptime() - start) }
        var pid = ""
        guard check("home", {
            var deadline = uptime() + 120
            if boot { try xcode.simctl(["boot", udid], timeout: 120) }
            if configure {
                if try prepareEnglish() {
                    try shutdown()
                    deadline = uptime() + 120
                    try xcode.simctl(["boot", udid], timeout: 120)
                } else if !boot {
                    try axe.send(.button(.home))
                }
            }
            // A disabled, unloaded UI service cannot arrive later. bootstatus
            // itself waits indefinitely for BackBoard in this case.
            let disabled = try Self.disabledLabels(launchctl(["print-disabled", "system"], timeout: max(0, min(10, deadline - uptime()))))
            let required = ["com.apple.backboardd", "com.apple.SpringBoard"]
            while true {
                let remaining = deadline - uptime()
                guard remaining > 0 else { throw LeanSimError.invalid("SpringBoard did not start in 120s.") }
                let loaded = try jobs(timeout: min(10, remaining))
                for label in required where disabled.contains(label) && loaded[label] == nil {
                    throw LeanSimError.invalid("\(label) disabled and absent after boot.")
                }
                if let value = loaded["com.apple.SpringBoard"], Int(value) != nil { pid = value; break }
                Thread.sleep(forTimeInterval: 0.5)
            }
            try axe.waitForTree(timeout: deadline - uptime()) { tree in
                nodes(tree).contains { group in
                    group["AXUniqueId"] as? String == "Home screen icons" && nodes(group).contains {
                        $0["type"] as? String == "Button" && $0["AXLabel"] as? String != nil
                            && ($0["AXValue"] as? String ?? "").isEmpty
                    }
                }
            }
            return "SpringBoard \(pid), Home Screen icons present."
        }) else { return report() }

        check("springboard") {
            let deadline = uptime() + 20
            repeat {
                Thread.sleep(forTimeInterval: min(2, max(0, deadline - uptime())))
                guard try jobs()["com.apple.SpringBoard"] == pid else {
                    throw LeanSimError.invalid("SpringBoard PID \(pid) changed or disappeared.")
                }
            } while uptime() < deadline
            return "PID \(pid) stable for 20s."
        }
        // Every functional check can pass on a device that never settles: with sleepd
        // disabled, SpringBoard retried its connection ~2,700 times a second and held
        // a whole core while everything still worked. Go home, let it settle, and
        // measure the CPU time the device's processes actually use.
        check("quiet") {
            // Before any UI work: Settings search alone launches ~40 App Intents
            // extensions, which would make even a stock device look busy.
            let cores = try cpuCores(over: 10)
            guard cores < 0.5 else {
                throw LeanSimError.invalid(String(format: "The device uses %.2f cores at idle; something is retrying or crash-looping.", cores))
            }
            return String(format: "%.2f cores at idle.", cores)
        }
        check("widget") {
            // A lean Home Screen has no widgets on purpose (they restart forever
            // without the services they need), so there is nothing to look for.
            if try homeScreenWidgetCount() == 0 { return "No widgets on the Home Screen; skipped." }
            try axe.waitForTree(timeout: 20) { tree in
                nodes(tree).contains {
                    $0["type"] as? String == "Button" && ($0["AXValue"] as? String)?.hasPrefix("Widget") == true
                }
            }
            return "Widget present on Home Screen."
        }
        if check("settings", {
            _ = try xcode.simctl(["launch", "--terminate-running-process", udid, "com.apple.Preferences"])
            try axe.waitFor(id: "com.apple.settings.general", timeout: 30)
            return "General row visible."
        }) {
            check("keyboard") { try keyboard(axe) }
        }
        check("open_url") {
            // iOS 27.2 rejects direct about: and data: dispatch (LaunchServices
            // error 115). Use Safari's start-page scheme, then navigate offline.
            do { try openURL("about:blank") }
            catch LeanSimError.command(_, _, let error) where error.contains("115") {
                try openURL("x-safari-https:")
                try axe.waitFor(id: "TabBarItemTitle", timeout: 30)
                try axe.send(.tap(.id("TabBarItemTitle")))
                // iOS 27.2 edits in a field with id URL. iOS 27.3 shows its search
                // screen instead, and its editing field has no id. That can open with
                // an address in it, and then only the cancel button tells.
                var namedField = false
                try axe.waitForTree(timeout: 15) { tree in
                    let ids = nodes(tree).compactMap { $0["AXUniqueId"] as? String }
                    namedField = ids.contains("URL")
                    return namedField || ["UniversalSearchFirstTimeExperienceView", "VoiceSearchButton", "CancelBarItemButton"].contains(where: ids.contains)
                }
                try axe.send(.type("about:blank"))
                if namedField {
                    try axe.waitForTree(timeout: 10) { tree in
                        nodes(tree).contains { $0["AXUniqueId"] as? String == "URL" && $0["AXValue"] as? String == "about:blank" }
                    }
                } else {
                    Thread.sleep(forTimeInterval: 1)
                }
                try axe.send(.type("\n"))
            }
            try axe.waitForTree(timeout: 30) { tree in
                let elements = nodes(tree)
                return elements.first?["AXLabel"] as? String == "Safari" && elements.contains {
                    $0["AXUniqueId"] as? String == "TabBarItemTitle" && $0["AXValue"] as? String == "about:blank"
                }
            }
            return "Safari displays about:blank."
        }
        if let path = ProcessInfo.processInfo.environment["LEANSIM_SMOKE_APP"], !path.isEmpty {
            check("app") {
                let info = URL(fileURLWithPath: path).appendingPathComponent("Info.plist")
                struct App: Decodable { let CFBundleIdentifier: String }
                let bundle = try PropertyListDecoder().decode(App.self, from: Data(contentsOf: info)).CFBundleIdentifier
                try install(path: path)
                let result = try launch(bundle: bundle)
                guard let pid = result.split(separator: " ").last, Int(pid) != nil else {
                    throw LeanSimError.invalid("Cannot determine launch PID from \(result).")
                }
                Thread.sleep(forTimeInterval: 10)
                guard try jobs().values.contains(String(pid)) else { throw LeanSimError.invalid("\(bundle) exited.") }
                return "\(bundle) PID \(pid) alive after 10s."
            }
        }
        return report()
    }

    // Stock iOS 27.2's global Settings search can have no CoreSpotlight
    // indexers (-2001). Search a known row in Settings' local dictionary
    // instead. Check the result subtree, never the field or predictions.
    private func keyboard(_ axe: AXe) throws -> String {
        func tap(_ target: TapTarget) throws {
            try axe.send(.tap(target))
            Thread.sleep(forTimeInterval: 0.6)
        }
        func tapNode(_ matches: (Node) -> Bool) throws {
            var target: TapTarget?
            func find(_ timeout: Double) throws {
                try axe.waitForTree(timeout: timeout) { tree in
                    guard let node = nodes(tree).first(where: matches), let frame = node["frame"] as? [String: Double],
                        let x = frame["x"], let y = frame["y"], let w = frame["width"], let h = frame["height"]
                    else { return false }
                    target = .point(x + w/2, y + h/2)
                    return true
                }
            }
            // Short screens and large text push rows below the fold: scroll and look again.
            var scrolls = 0
            while true {
                do { try find(scrolls == 0 ? 8 : 4); break }
                catch LeanSimError.timedOut where scrolls < 4 {
                    scrolls += 1
                    try axe.send(.swipe(startX: 180, startY: 480, endX: 180, endY: 200, duration: 0.3))
                    Thread.sleep(forTimeInterval: 0.6)
                }
            }
            if let target { try tap(target) }
        }
        for id in ["com.apple.settings.general", "com.apple.settings.general.keyboard", "USER_DICTIONARY"] {
            try tapNode { $0["AXUniqueId"] as? String == id && $0["type"] as? String == "Button" }
        }
        let token = "leansim" + UUID().uuidString.prefix(8).lowercased()
        try axe.waitFor(id: "Text Replacement", timeout: 15)
        try tapNode { $0["type"] as? String == "Button" && $0["AXLabel"] as? String == "Add" }
        try axe.waitFor(id: "WORD", timeout: 15)
        try axe.send(.type("keyboard"))
        try tapNode { $0["type"] as? String == "TextField" && $0["AXLabel"] as? String == "Shortcut" }
        try axe.send(.type(token))
        try axe.waitFor(text: token)
        try tapNode { $0["type"] as? String == "Button" && $0["AXLabel"] as? String == "Save" }
        do {
            try axe.waitFor(text: token)
            try tapNode { $0["subrole"] as? String == "AXSearchField" }
            try axe.waitFor(id: "inputView")
            try axe.send(.type("keyboard"))
            var swipe: Input?
            try axe.waitForTree(timeout: 20) { tree in
                let elements = nodes(tree)
                guard elements.contains(where: {
                    $0["type"] as? String == "TextField" && $0["AXValue"] as? String == "keyboard"
                }), let results = elements.first(where: { $0["AXLabel"] as? String == "Search results" }),
                    let rows = results["children"] as? [Node] else { return false }
                for row in rows {
                    let labels = nodes(row).compactMap { $0["AXLabel"] as? String }
                    guard labels.contains(token), labels.contains("keyboard"),
                          let frame = row["frame"] as? [String: Double],
                          let w = frame["width"], let y = frame["y"], let h = frame["height"] else { continue }
                    swipe = .swipe(startX: w * 0.85, startY: y + h/2, endX: w * 0.15, endY: y + h/2, duration: 0.6)
                    return true
                }
                return false
            }
            guard let swipe else { throw LeanSimError.invalid("Missing result row.") }
            try axe.send(swipe)
            try tapNode { $0["type"] as? String == "Button" && $0["AXLabel"] as? String == "Delete" }
            try axe.waitForTree(timeout: 10) { tree in
                guard let results = nodes(tree).first(where: { $0["AXLabel"] as? String == "Search results" }) else { return false }
                return !nodes(results).contains { $0["AXLabel"] as? String == token }
            }
        } catch {
            throw LeanSimError.invalid("Settings search failed (check Text Replacement for \(token)): \(error)")
        }
        return "Typed keyboard and found the matching Settings text replacement. Removed test row."
    }
}

extension Simulator {
    /// Sample surviving process identities separately. Exiting processes must
    /// never subtract their lifetime CPU from the work of surviving processes.
    static func cpuDelta(_ before: [String: Double], _ after: [String: Double]) -> Double {
        after.reduce(0) { sum, item in sum + max(0, item.value - (before[item.key] ?? 0)) }
    }

    public func cpuCores(over seconds: Double) throws -> Double {
        guard seconds.isFinite, seconds > 0 else { throw LeanSimError.invalid("Invalid CPU interval.") }
        func snapshot() throws -> [String: Double] {
            let ps = Command(executable: "/bin/ps", environment: ["LC_ALL": "C"])
            let table = try ps.run(["-axo", "pid=,ppid=,command="]).text
            let (pids, _) = try FootprintMeter.tree(of: udid, psOutput: table)
            let times = try ps.run(["-o", "pid=,lstart=,time=", "-p", pids.map(String.init).joined(separator: ",")]).text
            var result = [String: Double]()
            for line in times.split(separator: "\n") {
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard let time = fields.last, fields.count >= 3 else { continue }
                result[fields.dropLast().joined(separator: " ")] = Self.seconds(String(time))
            }
            guard !result.isEmpty else { throw LeanSimError.invalid("Missing CPU samples.") }
            return result
        }
        var last = try snapshot()
        let start = uptime()
        var total = 0.0
        repeat {
            Thread.sleep(forTimeInterval: max(0, min(1, start + seconds - uptime())))
            let next = try snapshot()
            total += Self.cpuDelta(last, next)
            last = next
        } while uptime() < start + seconds
        return total / (uptime() - start)
    }

    /// ps TIME: [[dd-]hh:]mm:ss.ss
    static func seconds(_ text: String) -> Double {
        var days = 0.0
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        if let dash = rest.firstIndex(of: "-") { days = Double(rest[..<dash]) ?? 0; rest = rest[rest.index(after: dash)...] }
        return rest.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) } + days * 86400
    }
}

extension Simulator {
    public var dataDirectory: URL {
        xcode.devicesRoot.appendingPathComponent("\(udid)/data")
    }

    var iconStateURL: URL { dataDirectory.appendingPathComponent("Library/SpringBoard/IconState.plist") }

    /// Widgets and widget stacks on Home Screen pages (not the Today view).
    public func homeScreenWidgetCount() throws -> Int {
        guard let data = FileManager.default.contents(atPath: iconStateURL.path) else { return 0 }
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let pages = plist?["iconLists"] as? [[Any]] ?? []
        return pages.joined().filter { item in
            guard let dict = item as? [String: Any] else { return false }
            return dict["elementType"] as? String == "widget" || dict["elements"] != nil
        }.count
    }

    /// Remove every widget and stack from the Home Screen and the Today view.
    /// The device must be shut down, or SpringBoard writes its own layout back.
    public func removeHomeScreenWidgets() throws -> Int {
        guard try state() == "Shutdown" else { throw LeanSimError.invalid("Shut the device down first.") }
        guard let data = FileManager.default.contents(atPath: iconStateURL.path),
              var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return 0 }
        func isWidget(_ item: Any) -> Bool {
            guard let dict = item as? [String: Any] else { return false }
            return dict["elementType"] as? String == "widget" || dict["elements"] != nil
        }
        let pages = plist["iconLists"] as? [[Any]] ?? []
        let removed = pages.joined().filter(isWidget).count + ((plist["today"] as? [Any])?.count ?? 0)
        plist["iconLists"] = pages.map { $0.filter { !isWidget($0) } }
        plist["today"] = [Any]()
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            .write(to: iconStateURL, options: .atomic)
        return removed
    }
}
