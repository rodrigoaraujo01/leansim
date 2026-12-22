import Darwin
import Foundation

/// A snapshot taken after obtaining the boot permit, so two independent MCP
/// processes cannot both rely on the same pre-boot headroom.
struct BootAdmission {
    let available: Int?
    let pressure: Int?
    let diskBytes: Int64?

    static func current() -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let disk = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Self(available: HostMemory.level, pressure: HostMemory.pressure,
                    diskBytes: disk?.volumeAvailableCapacity.map(Int64.init))
    }

    func check(minimum: Int) throws {
        guard let pressure, let available, let diskBytes else {
            throw LeanSimError.invalid("Cannot verify host memory pressure or disk capacity. Retry before booting.")
        }
        guard pressure == 1 else {
            throw LeanSimError.invalid("Host memory pressure is elevated (level \(pressure)). Release a device or retry when pressure is normal.")
        }
        guard available >= minimum else {
            throw LeanSimError.invalid("Only \(available)% memory available (need \(minimum)%). Release a device or retry later.")
        }
        guard diskBytes >= 2 * 1024 * 1024 * 1024 else {
            throw LeanSimError.invalid("Less than 2 GiB available on the simulator volume. Free disk space before booting.")
        }
    }

    static let permitURL = FileManager.default.temporaryDirectory.appendingPathComponent("org.leansim.boot.lock")

    static func permit(at url: URL = permitURL, timeout: Double = 120) throws -> FileLock {
        try FileLock.acquire(anyOf: [url], timeout: timeout, waitingFor: "another simulator boot")
    }

    static func serialized<T>(at url: URL = permitURL, timeout: Double = 120, _ body: () throws -> T) throws -> T {
        let lock = try permit(at: url, timeout: timeout)
        defer { lock.unlock() }
        return try body()
    }
}
