import Foundation

/// An exclusive flock, shared by every leansim process on the Mac. The kernel drops it if the holder dies.
final class FileLock: @unchecked Sendable {
    private var descriptor: Int32
    private let guardian = NSLock()

    /// Nil when someone else holds it.
    init?(trying url: URL) throws {
        let opened = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard opened >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        descriptor = opened
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(opened)
            descriptor = -1
            if code == EWOULDBLOCK || code == EINTR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    func unlock() {
        guardian.lock()
        defer { guardian.unlock() }
        if descriptor >= 0 {
            // Closing alone is not enough: a process being started right now has a copy until it execs.
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        descriptor = -1
    }

    deinit { unlock() }

    /// The first of `urls` to come free.
    static func acquire(anyOf urls: [URL], timeout: Double, waitingFor what: String) throws -> FileLock {
        for url in urls {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            for url in urls { if let lock = try FileLock(trying: url) { return lock } }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw LeanSimError.timedOut(tool: "resource queue", stderr: "Still waiting for \(what).")
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
}

enum BuildLocks {
    /// How many xcodebuild runs leansim allows at once on this Mac, across processes.
    static let concurrentBuilds = 2
    static let timeout: Double = 1800

    @TaskLocal static var directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("leansim/locks")

    /// One writer per DerivedData. Hold it until the built app has been installed everywhere,
    /// so another agent's build cannot replace the app halfway through. Take it before a slot.
    static func derivedData(_ request: BuildRequest, timeout: Double = timeout) throws -> FileLock {
        let name = URL(fileURLWithPath: request.derivedData).lastPathComponent
        return try .acquire(anyOf: [directory.appendingPathComponent(name + ".lock")], timeout: timeout,
                            waitingFor: "another build of \(request.scheme)")
    }

    static func slot(timeout: Double = timeout) throws -> FileLock {
        try .acquire(anyOf: (0..<concurrentBuilds).map { directory.appendingPathComponent("build-slot-\($0).lock") },
                     timeout: timeout, waitingFor: "one of \(concurrentBuilds) build slots")
    }
}
