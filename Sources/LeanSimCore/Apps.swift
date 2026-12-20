import Foundation

extension Simulator {
    public func install(path: String) throws {
        try xcode.simctl(["install", udid, URL(fileURLWithPath: path).path], timeout: 180)
    }

    public func launch(bundle: String, args: [String] = [], env: [String: String] = [:]) throws -> String {
        var variables: [String: String] = [:]
        for (key, value) in env {
            guard !key.isEmpty, !key.contains("=") else { throw LeanSimError.invalid("Invalid environment key: \(key)") }
            variables["SIMCTL_CHILD_" + key] = value
        }
        return try launchCapturing(bundle: bundle, args: args, env: variables)
    }

    public func terminate(bundle: String) throws { try xcode.simctl(["terminate", udid, bundle]) }
    public func uninstall(bundle: String) throws { try xcode.simctl(["uninstall", udid, bundle]) }
    public func openURL(_ url: String) throws { try xcode.simctl(["openurl", udid, url]) }
}
