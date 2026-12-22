import Foundation

/// Points a device's copied data at that device, before its first boot.
///
/// A device's data holds absolute paths into its own directory. After a copy to another UDID,
/// by `simctl clone` or from a pool template, they still lead to the source, and booting does
/// not correct them all: stock apps (Safari, Maps, Photos), SpringBoard and Shortcuts then read
/// and write the source's files, which every copy shares. The copy must be shut down.
func detachCopiedData(_ data: URL, from source: String, to udid: String) throws {
    guard UUID(uuidString: source) != nil, UUID(uuidString: udid) != nil else {
        throw LeanSimError.invalid("Invalid UDID \(source) or \(udid).")
    }
    guard source != udid else { return }
    let files = FileManager.default
    func contents(_ path: String) -> [String] {
        (try? files.contentsOfDirectory(atPath: data.appendingPathComponent(path).path)) ?? []
    }

    // The app registry has the source's container paths. launchd's lsd rebuilds it when it is
    // missing, with the apps that are installed, whose own data is untouched.
    for name in contents("var/db/lsd") where name.hasSuffix(".csstore") {
        try files.removeItem(at: data.appendingPathComponent("var/db/lsd/\(name)"))
    }

    // Shortcuts' tool database and asset locks are reached through absolute links.
    // The enumerator does not follow links, so this never leaves `data`.
    guard let tree = files.enumerator(at: data, includingPropertiesForKeys: [.isSymbolicLinkKey], errorHandler: { _, _ in true }) else {
        throw LeanSimError.invalid("Cannot read \(data.path).")
    }
    var links: [(path: String, target: String)] = []
    for case let url as URL in tree {
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true else { continue }
        let target = try files.destinationOfSymbolicLink(atPath: url.path)
        if target.contains(source) { links.append((url.path, target.replacing(source, with: udid))) }
    }
    for link in links {
        try files.removeItem(atPath: link.path)
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: link.target)
    }

    // SpringBoard's wallpaper, the photo library locations, and where downloaded system assets
    // are. UDIDs have one length, so replacing one with another keeps a binary plist valid,
    // nested plists included.
    let old = Data(source.utf8), new = Data(udid.utf8)
    for folder in ["Library/Preferences", "private/var/MobileAsset/AssetsV2/persisted", "private/var/MobileAsset/AssetsV2/locks"] {
        guard let tree = files.enumerator(at: data.appendingPathComponent(folder), includingPropertiesForKeys: [.isRegularFileKey],
                                          errorHandler: { _, _ in true }) else { continue }
        for case let url as URL in tree {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            var bytes = try Data(contentsOf: url)
            var changed = false
            while let range = bytes.range(of: old) {
                bytes.replaceSubrange(range, with: new)
                changed = true
            }
            if changed { try bytes.write(to: url) }
        }
    }
}
