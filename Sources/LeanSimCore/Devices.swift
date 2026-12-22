import Foundation

public struct Device: Codable, Sendable {
    public let name: String
    public let udid: String
    public let state: String
    public let runtime: String
    public let isAvailable: Bool
}

struct Inventory: Decodable {
    struct Entry: Decodable {
        let name, udid, state: String
        let isAvailable: Bool
    }
    let devices: [String: [Entry]]

    var all: [Device] {
        devices.keys.sorted().flatMap { runtime in
            devices[runtime, default: []].map {
                Device(name: $0.name, udid: $0.udid, state: $0.state,
                       runtime: runtime, isAvailable: $0.isAvailable)
            }
        }
    }

    func resolve(_ selector: String) throws -> Device {
        let list = all
        if let match = list.first(where: { $0.udid.caseInsensitiveCompare(selector) == .orderedSame }) {
            return match
        }
        let matches = list.filter { $0.name == selector }
        guard let match = matches.first else { throw LeanSimError.invalid("Unknown simulator: \(selector)") }
        guard matches.count == 1 else { throw LeanSimError.invalid("Ambiguous name: \(selector). Use a UDID.") }
        return match
    }
}

extension Xcode {
    func inventory() throws -> Inventory {
        try simctl(["list", "devices", "-j"]).decode(Inventory.self, tool: "simctl list")
    }

    public func listDevices(device: String? = nil) throws -> [Device] {
        let inventory = try inventory()
        if let device { return [try inventory.resolve(device)] }
        return inventory.all
    }

    public func simulator(_ selector: String) throws -> Simulator {
        let device = try inventory().resolve(selector)
        return Simulator(xcode: self, udid: device.udid)
    }

    public func create(name: String, model: String, runtime: String) throws -> String {
        try newDevice(["create", name, model, runtime])
    }

    fileprivate func newDevice(_ arguments: [String]) throws -> String {
        let output = try simctl(arguments, timeout: 180)
        guard let uuid = UUID(uuidString: output.text) else {
            throw LeanSimError.malformed(tool: "simctl", reason: "Expected a UDID", stderr: output.stderr)
        }
        return uuid.uuidString
    }
}

/// Bound to one CoreSimulator UDID. Never pass a raw selector (even "all" or
/// "booted") to simctl or AXe.
public struct Simulator: Sendable {
    let xcode: Xcode
    public let udid: String

    public func clone(name: String) throws -> String {
        let id = try xcode.newDevice(["clone", udid, name])
        let copy = Simulator(xcode: xcode, udid: id)
        do { try detachCopiedData(copy.dataDirectory, from: udid, to: id) }
        catch {
            try? copy.delete()
            throw error
        }
        return id
    }
    public func boot() throws { try boot(minimum: 0) }

    func boot(minimum: Int) throws {
        try BootAdmission.serialized {
            try BootAdmission.current().check(minimum: minimum)
            try bootAndRepair()
            try bootOutLateJobs()
        }
    }

    func bootAndRepair() throws {
        // launchd_sim's overrides live outside the device's files, keyed by UDID: a clone lacks
        // them while carrying the record of what leansim disabled. Put them back before booting.
        _ = try? writeLostOverrides()
        try xcode.simctl(["bootstatus", udid, "-b"], timeout: 300)
        // If launchd did not take them, the device booted stock: disable them through launchctl
        // and reboot once, so nothing a stock boot started stays resident.
        if try restoreLostOverrides() {
            try shutdown()
            try xcode.simctl(["bootstatus", udid, "-b"], timeout: 300)
        }
    }
    public func shutdown() throws { try xcode.simctl(["shutdown", udid]) }
    public func erase() throws { try xcode.simctl(["erase", udid], timeout: 180) }
    /// Deletes the device and its checkpoints.
    public func delete() throws {
        try xcode.simctl(["delete", udid])
        _ = try? CheckpointStore().deleteAll(udid: udid)
        try? BaselineStore(state: PoolStore().directory).delete(udid)
    }
}
