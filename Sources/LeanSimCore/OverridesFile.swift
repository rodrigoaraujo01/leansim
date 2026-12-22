import Darwin
import Foundation

/// What leansim recorded inside a device about its profile, read from the host.
/// Current only while the device is shut down: a booted one keeps newer values in memory.
struct ProfileRecord {
    let owned, late, enabled: Set<String>

    init(data: URL) throws {
        let url = data.appendingPathComponent("Library/Preferences/org.leansim.profiles.plist")
        let record = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
        func values(_ key: String) throws -> Set<String> {
            guard let text = record?[key] as? String else { return [] }
            return try JSONDecoder().decode(Set<String>.self, from: Data(text.utf8))
        }
        owned = try values("owned")
        late = try values("late")
        enabled = try values("enabled")
    }
}

/// The launchd overrides of one device, in the file its launchd_sim reads at every boot and
/// rewrites on `launchctl enable` and `disable`: label → whether it is disabled.
///
/// The file is outside the device's directory, so `simctl clone` doesn't copy it. Writing it
/// before a clone's first boot makes that boot lean. The location is not documented by Apple.
/// Learned from attrapp by David Everlöf (https://github.com/everlof/attrapp).
struct OverridesFile {
    static let defaultRoot = URL(fileURLWithPath: "/private/var/tmp")

    let folder: URL
    var file: URL { folder.appendingPathComponent("disabled.plist") }

    init(udid: String, root: URL = defaultRoot) {
        folder = root.appendingPathComponent("com.apple.CoreSimulator.SimDevice.\(udid)")
    }

    func read() throws -> [String: Bool] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
        guard let overrides = plist as? [String: Bool] else {
            throw LeanSimError.invalid("Unexpected contents in \(file.path).")
        }
        return overrides
    }

    /// Adds the labels that are not disabled yet and keeps every other override.
    /// Returns whether it changed the file. The device must be shut down.
    func disable(_ labels: Set<String>) throws -> Bool {
        try Profile.validate(labels.sorted())
        guard !labels.isEmpty else { return false }
        try prepareFolder()
        var overrides = try read()
        let missing = labels.filter { overrides[$0] != true }
        guard !missing.isEmpty else { return false }
        for label in missing { overrides[label] = true }
        try PropertyListSerialization.data(fromPropertyList: overrides, format: .xml, options: 0).write(to: file, options: .atomic)
        return true
    }

    /// Every account can create names in /private/var/tmp, so use only a real folder of this user.
    private func prepareFolder() throws {
        if mkdir(folder.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw LeanSimError.invalid("\(folder.path) is not a folder of this user.")
        }
    }
}

extension Simulator {
    var overridesFile: OverridesFile { OverridesFile(udid: udid, root: xcode.overridesRoot) }

    /// Before a boot: disables the services this device records as leansim's, if launchd's file
    /// lacks any, as after a clone. Returns whether it did. The caller still checks after booting,
    /// because a runtime could ignore the file.
    func writeLostOverrides() throws -> Bool {
        guard let record = try? ProfileRecord(data: dataDirectory), !record.owned.isEmpty,
              try state() == "Shutdown" else { return false }
        return try overridesFile.disable(record.owned)
    }

    /// Whether launchd kept this device's overrides in the file, which shows that the installed
    /// runtime uses it, so copies of this device can boot lean the first time.
    func keepsOverridesInFile() -> Bool {
        guard let record = try? ProfileRecord(data: dataDirectory), !record.owned.isEmpty,
              let overrides = try? overridesFile.read() else { return false }
        return record.owned.allSatisfy { overrides[$0] == true }
    }
}
