import Foundation

/// Direct setup an agent would otherwise act out in Settings.
public struct DeviceSettings: Codable, Sendable {
    public var appearance: String?
    public var contentSize: String?
    public var increaseContrast: Bool?
    /// BCP-47, e.g. pt-BR. Changing it reboots the device.
    public var locale: String?
    /// "clean" (9:41, full bars, charged) or "clear".
    public var statusBar: String?
    /// "latitude,longitude" or "clear".
    public var location: String?
    /// Read by apps at launch: relaunch to see it.
    public var reduceMotion: Bool?

    public init() {}
    public var isEmpty: Bool {
        [appearance, contentSize, locale, statusBar, location].allSatisfy { $0 == nil } && increaseContrast == nil && reduceMotion == nil
    }
}

public enum PermissionAction: String, Sendable, CaseIterable { case grant, revoke, reset }

public enum AppDataAction: String, Sendable, CaseIterable { case path, list, read, write, defaults, sql }

extension Simulator {
    /// Applies each given setting and says what it did, one line each.
    public func apply(_ settings: DeviceSettings) throws -> [String] {
        guard !settings.isEmpty else { throw LeanSimError.invalid("Nothing to set.") }
        var done: [String] = []
        if let value = settings.appearance { try setAppearance(value); done.append("appearance \(value)") }
        if let value = settings.contentSize { try setContentSize(value); done.append("content size \(value)") }
        if let on = settings.increaseContrast {
            try xcode.simctl(["ui", udid, "increase_contrast", on ? "enabled" : "disabled"])
            done.append("increase contrast \(on ? "on" : "off")")
        }
        if let on = settings.reduceMotion {
            try writeDefault("com.apple.Accessibility", "ReduceMotionEnabled", ["-bool", on ? "YES" : "NO"])
            done.append("reduce motion \(on ? "on" : "off") (apps see it when relaunched)")
        }
        if let value = settings.statusBar {
            switch value {
            case "clean": try cleanStatusBar()
            case "clear": try xcode.simctl(["status_bar", udid, "clear"])
            default: throw LeanSimError.invalid("status_bar is clean or clear.")
            }
            done.append("status bar \(value)")
        }
        if let value = settings.location {
            if value == "clear" {
                try xcode.simctl(["location", udid, "clear"])
            } else {
                let parts = value.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard parts.count == 2, (-90...90).contains(parts[0]), (-180...180).contains(parts[1]) else {
                    throw LeanSimError.invalid("location is \"latitude,longitude\" or clear.")
                }
                try xcode.simctl(["location", udid, "set", "\(parts[0]),\(parts[1])"])
            }
            done.append("location \(value)")
        }
        if let value = settings.locale { done.append(try setLocale(value)) }
        return done
    }

    /// Sets the language and region, rebooting when they change. Apps and the pool's
    /// screen cache start over.
    func setLocale(_ value: String) throws -> String {
        let parsed = try DeviceLocale(value)
        let locale = parsed.tag, appleLocale = parsed.region
        let domain = ".GlobalPreferences"
        let languages = (try? xcode.simctl(["spawn", udid, "defaults", "read", domain, "AppleLanguages"]).text) ?? ""
        let current = (try? xcode.simctl(["spawn", udid, "defaults", "read", domain, "AppleLocale"]).text) ?? ""
        let first = languages.split(whereSeparator: { "()\",\n ".contains($0) }).first.map(String.init)
        if first == locale, current == appleLocale { return "locale \(locale) (unchanged)" }
        try writeDefault(domain, "AppleLanguages", ["-array", locale])
        try writeDefault(domain, "AppleLocale", ["-string", appleLocale])
        let start = ProcessInfo.processInfo.systemUptime
        try shutdown()
        try boot()
        return String(format: "locale %@ (rebooted in %.0f s)", locale, ProcessInfo.processInfo.systemUptime - start)
    }

    /// Sets the language and region of a shut-down device, which its next boot picks up without
    /// an extra reboot. Returns whether they changed.
    func writeLocale(_ locale: DeviceLocale) throws -> Bool {
        guard try state() == "Shutdown" else { throw LeanSimError.invalid("Shut \(udid) down before writing its locale.") }
        return try locale.write(to: dataDirectory.appendingPathComponent("Library/Preferences/.GlobalPreferences.plist"))
    }

    /// Services `simctl privacy` takes, plus camera, which it accepts without listing it.
    public static let privacyServices = ["all", "calendar", "camera", "contacts-limited", "contacts", "location",
                                         "location-always", "photos-add", "photos", "media-library", "microphone",
                                         "motion", "reminders", "siri"]

    public func permission(_ action: PermissionAction, service: String, bundle: String?) throws -> String {
        if service == "notifications" {
            throw LeanSimError.invalid("Notifications cannot be granted ahead of time on the simulator. "
                + "Answer the app's prompt with alert (button: \"Allow\").")
        }
        guard Self.privacyServices.contains(service) else {
            throw LeanSimError.invalid("Unknown service \(service). One of: \(Self.privacyServices.joined(separator: ", ")).")
        }
        guard bundle != nil || action == .reset else { throw LeanSimError.invalid("\(action.rawValue) needs a bundle.") }
        try xcode.simctl(["privacy", udid, action.rawValue, service] + (bundle.map { [$0] } ?? []))
        return "\(action.rawValue) \(service)\(bundle.map { " for \($0)" } ?? "") (a running app may have been terminated)"
    }

    /// Refuses bundle identifiers that could act as paths: letters, digits, `.`, `-` and `_` only.
    public static func validateBundle(_ bundle: String) throws {
        guard bundle.range(of: #"^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$"#, options: .regularExpression) != nil,
              bundle.count <= 255 else {
            throw LeanSimError.invalid("Invalid bundle identifier \(bundle).")
        }
    }

    /// The app's container: `data` (default), `app` (the bundle) or an app group id.
    /// Whatever simctl answers, the result must be a container inside this device.
    public func container(bundle: String, kind: String = "data") throws -> URL {
        try Self.validateBundle(bundle)
        guard kind.range(of: #"^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$"#, options: .regularExpression) != nil else {
            throw LeanSimError.invalid("Invalid container \(kind).")
        }
        let path = try xcode.simctl(["get_app_container", udid, bundle, kind]).text
        guard !path.isEmpty else { throw LeanSimError.invalid("\(bundle) has no \(kind) container.") }
        return try Self.checkContainer(URL(fileURLWithPath: path), device: dataDirectory)
    }

    /// `path`, resolved, if it is a container directory under `device`/Containers; throws otherwise.
    static func checkContainer(_ path: URL, device: URL) throws -> URL {
        let resolved = path.resolvingSymlinksInPath().standardizedFileURL
        let containers = device.appendingPathComponent("Containers").resolvingSymlinksInPath().standardizedFileURL
        let inside = resolved.path.hasPrefix(containers.path + "/")
        var isDirectory: ObjCBool = false
        guard inside, FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LeanSimError.invalid("simctl returned \(path.path), which is not a container of this device. Refusing to touch it.")
        }
        return resolved
    }

    /// `relative` inside `root`, refusing anything that resolves outside it.
    static func resolve(_ relative: String?, in root: URL) throws -> URL {
        guard let relative, !relative.isEmpty, relative != "." else { return root }
        // Symlinks resolve only on paths that exist, so resolve the deepest existing
        // ancestor and put the rest back: a new file under a link to elsewhere is caught too.
        var existing = root.appendingPathComponent(relative).standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: existing.path)) != nil {
                throw LeanSimError.invalid("\(relative) goes through a broken link.")
            }
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        let url = rest.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
        guard url.path == root.path || url.path.hasPrefix(root.path + "/") else {
            throw LeanSimError.invalid("\(relative) is outside the container.")
        }
        return url
    }

    /// Reads and writes an app's files, preferences and SQLite stores.
    public func appData(bundle: String, action: AppDataAction, path: String? = nil, container kind: String = "data",
                        content: String? = nil, key: String? = nil, value: String? = nil, type: String? = nil,
                        query: String? = nil) throws -> String {
        let root = try container(bundle: bundle, kind: kind)
        let manager = FileManager.default
        switch action {
        case .path:
            return root.path
        case .list:
            let base = try Self.resolve(path, in: root)
            var lines: [String] = []
            let walker = manager.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])
            while let item = walker?.nextObject() as? URL {
                let relative = String(item.path.dropFirst(base.path.count + 1))
                if relative.split(separator: "/").count > 4 { walker?.skipDescendants(); continue }
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                lines.append(values?.isDirectory == true ? relative + "/" : "\(relative)  \(Self.size(values?.fileSize ?? 0))")
                if lines.count == 300 { lines.append("… (stopped at 300 entries; list a subdirectory)"); break }
            }
            return lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")
        case .read:
            let file = try Self.resolve(path, in: root)
            guard let data = manager.contents(atPath: file.path) else { throw LeanSimError.invalid("No file at \(path ?? "").") }
            if data.starts(with: Data("SQLite format 3".utf8)) {
                let json = try sqlite(file, "select name from sqlite_master where type='table' order by name")
                let rows = (try? JSONDecoder().decode([[String: String]].self, from: Data(json.utf8))) ?? []
                let tables = rows.compactMap { $0["name"] }.joined(separator: ", ")
                return "SQLite database, \(Self.size(data.count)). Query it with sql. Tables: \(tables)"
            }
            if data.starts(with: Data("bplist".utf8)) || file.pathExtension == "plist",
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
               let xml = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                return Self.clip(String(decoding: xml, as: UTF8.self))
            }
            guard let text = String(data: data, encoding: .utf8) else {
                return "Binary file, \(Self.size(data.count))."
            }
            return Self.clip(text)
        case .write:
            guard let content else { throw LeanSimError.invalid("write needs content.") }
            let file = try Self.resolve(path, in: root)
            guard file != root else { throw LeanSimError.invalid("write needs a file path.") }
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: file, options: .atomic)
            return "Wrote \(Self.size(content.utf8.count)) to \(file.path.dropFirst(root.path.count + 1))"
        case .defaults:
            // Through cfprefsd by plist path, so a running app and later launches agree.
            let plist = root.appendingPathComponent("Library/Preferences/\(bundle).plist").path
            if let key, let value {
                let flag: String
                switch type ?? "string" {
                case "string": flag = "-string"
                case "bool": flag = "-bool"
                case "int": flag = "-int"
                case "float": flag = "-float"
                default: throw LeanSimError.invalid("type is string, bool, int or float.")
                }
                try xcode.simctl(["spawn", udid, "defaults", "write", plist, key, flag, value])
                return "Set \(key) = \(value)"
            }
            do {
                return try xcode.simctl(["spawn", udid, "defaults", "read", plist] + (key.map { [$0] } ?? [])).text
            } catch LeanSimError.command(_, _, let stderr) where stderr.contains("does not exist") || stderr.contains("not found") {
                return key.map { "\($0) is not set." } ?? "No preferences yet."
            }
        case .sql:
            guard let query, !query.trimmingCharacters(in: .whitespaces).hasPrefix(".") else {
                throw LeanSimError.invalid("sql needs a query (no dot commands).")
            }
            return Self.clip(try sqlite(try Self.resolve(path, in: root), query))
        }
    }

    func sqlite(_ file: URL, _ query: String) throws -> String {
        try SQLiteReader.query(file, query)
    }

    static func size(_ bytes: Int) -> String {
        bytes < 1024 ? "\(bytes) B" : bytes < 1_048_576 ? String(format: "%.1f KB", Double(bytes) / 1024)
            : String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    static func clip(_ text: String, limit: Int = 65_536) -> String {
        text.utf8.count <= limit ? text : String(decoding: Data(text.utf8.prefix(limit)), as: UTF8.self)
            + "\n… (truncated at 64 KB)"
    }

    /// Puts an installed app back to a fresh install's state without reinstalling it:
    /// terminates it, empties its data container (and app group containers with `groups`),
    /// and resets its privacy permissions. `keychain` resets the whole device's keychain,
    /// since simctl cannot reset one app's items.
    public func resetApp(bundle: String, groups: Bool = false, keychain: Bool = false) throws -> [String] {
        try Self.validateBundle(bundle)
        _ = try? terminate(bundle: bundle)
        let manager = FileManager.default
        var done: [String] = []
        let data = try container(bundle: bundle)
        // Drop cfprefsd's cached copy first, or the app would get its old preferences back.
        let plist = data.appendingPathComponent("Library/Preferences/\(bundle).plist").path
        _ = try? xcode.simctl(["spawn", udid, "defaults", "delete", plist])
        var roots = [data]
        if groups {
            // Each line is "<group id>\t<path>". Take only the id and look the container up
            // again, so every root is checked to be inside this device before anything is deleted.
            let listing = (try? xcode.simctl(["get_app_container", udid, bundle, "groups"]).text) ?? ""
            for line in listing.split(separator: "\n") {
                guard let id = line.split(separator: "\t").first.map(String.init), !id.isEmpty else { continue }
                roots.append(try container(bundle: bundle, kind: id))
            }
        }
        for root in roots {
            let items = try manager.contentsOfDirectory(atPath: root.path)
            for item in items where item != ".com.apple.mobile_container_manager.metadata.plist" {
                try manager.removeItem(at: root.appendingPathComponent(item))
            }
            done.append("emptied \(root.path)")
        }
        for dir in ["Documents", "Library/Preferences", "Library/Caches", "tmp", "SystemData"] {
            try manager.createDirectory(at: data.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try xcode.simctl(["privacy", udid, "reset", "all", bundle])
        done.append("reset permissions")
        if keychain {
            try xcode.simctl(["keychain", udid, "reset"])
            done.append("reset the device keychain")
        }
        return done
    }
}

/// A language and region as iOS stores them: `AppleLanguages` en-US, `AppleLocale` en_US.
struct DeviceLocale: Equatable {
    let tag, region: String

    /// Accepts en-US and en_US.
    init(_ text: String) throws {
        let tag = text.replacing("_", with: "-")
        guard tag.wholeMatch(of: /[a-z]{2,3}(-[A-Za-z0-9]{2,8})*/) != nil else {
            throw LeanSimError.invalid("locale is a BCP-47 tag such as en-US or pt-BR.")
        }
        let parts = tag.split(separator: "-")
        self.tag = tag
        region = parts.dropFirst().first { $0.count == 2 }.map { "\(parts[0])_\($0.uppercased())" } ?? String(parts[0])
    }

    /// Changes only the two keys of a global preferences file.
    func write(to url: URL) throws -> Bool {
        guard var values = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any] else {
            throw LeanSimError.invalid("Cannot read \(url.path).")
        }
        if (values["AppleLanguages"] as? [String])?.first == tag, values["AppleLocale"] as? String == region { return false }
        values["AppleLanguages"] = [tag]
        values["AppleLocale"] = region
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: url, options: .atomic)
        return true
    }
}
