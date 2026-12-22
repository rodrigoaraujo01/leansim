import Foundation
import Testing
@testable import LeanSimCore

private func ips(udid: String, pid: Int = 77, lastException: Bool = false) -> Data {
    let header = #"{"app_name":"Demo","timestamp":"2026-12-16 10:23:32.00 -0300","bundleID":"com.example.demo","name":"Demo"}"#
    var body: [String: Any] = [
        "procName": "Demo", "pid": pid,
        "coalitionName": "com.apple.CoreSimulator.SimDevice.\(udid)",
        "exception": ["type": "EXC_BREAKPOINT", "signal": "SIGTRAP"],
        "termination": ["namespace": "SIGNAL", "indicator": "Trace/BPT trap: 5", "byProc": "exc handler"],
        "asi": ["libswiftCore.dylib": ["Demo/Parser.swift:12: Fatal error: Index out of range"]],
        "faultingThread": 0,
        "usedImages": [["name": "libswiftCore.dylib", "path": "/usr/lib/swift/libswiftCore.dylib"],
                       ["name": "Demo.debug.dylib", "path": "/Devices/X/Demo.app/Demo.debug.dylib"]],
        "threads": [["queue": "com.apple.main-thread", "frames": [
            ["imageIndex": 0, "symbol": "_assertionFailure(_:_:file:line:flags:)", "symbolLocation": 208],
            ["imageIndex": 1, "symbol": "Parser.parse(_:)", "symbolLocation": 40, "sourceFile": "Parser.swift", "sourceLine": 12],
            ["imageIndex": 1, "imageOffset": 4096],
        ]]],
    ]
    if lastException { body["lastExceptionBacktrace"] = [["imageIndex": 1, "symbol": "-[Demo explode]", "symbolLocation": 4]] }
    return Data((header + "\n").utf8) + (try! JSONSerialization.data(withJSONObject: body))
}

@Test func crashReportSummarizesTheCrashedThread() throws {
    let report = try #require(try CrashReport(ips: ips(udid: "U1"), path: "/r.ips", udid: "U1"))
    #expect(report.bundle == "com.example.demo")
    #expect(report.exception == "EXC_BREAKPOINT (SIGTRAP)")
    #expect(report.termination == "SIGNAL Trace/BPT trap: 5 by exc handler")
    #expect(report.message == "Demo/Parser.swift:12: Fatal error: Index out of range")
    #expect(report.thread == "Crashed thread 0 (com.apple.main-thread)")
    #expect(report.frames == [
        "  0  libswiftCore.dylib  _assertionFailure(_:_:file:line:flags:) + 208",
        "› 1  Demo.debug.dylib  Parser.parse(_:) + 40  (Parser.swift:12)",
        "› 2  Demo.debug.dylib + 4096",
    ])
    // Another device's crash is not this one's.
    #expect(try CrashReport(ips: ips(udid: "U2"), path: "/r.ips", udid: "U1") == nil)
    let thrown = try #require(try CrashReport(ips: ips(udid: "U1", lastException: true), path: "/r.ips", udid: "U1"))
    #expect(thrown.thread == "Exception backtrace")
    #expect(thrown.frames == ["› 0  Demo.debug.dylib  -[Demo explode] + 4"])
}

@Test func latestCrashPicksThisDevicesNewestMatch() throws {
    try withDirectory { dir in
        try ips(udid: "OTHER", pid: 1).write(to: dir.appendingPathComponent("Demo-1.ips"))
        try ips(udid: "AA000000-0000-0000-0000-000000000001", pid: 2).write(to: dir.appendingPathComponent("Demo-2.ips"))
        try Data("not json".utf8).write(to: dir.appendingPathComponent("Broken.ips"))
        let sim = Simulator(xcode: Xcode(developerDir: "/fake", executable: "/usr/bin/false"),
                            udid: "AA000000-0000-0000-0000-000000000001")
        #expect(try sim.latestCrash(reports: dir)?.pid == 2)
        #expect(try sim.latestCrash(bundle: "com.example.other", reports: dir) == nil)
        #expect(try sim.latestCrash(pid: 1, reports: dir) == nil)
        #expect(try sim.latestCrash(after: Date(timeIntervalSinceNow: 60), reports: dir) == nil)
    }
}

@Test func logTailReadsOnlyTheEndOfALargeFile() throws {
    try withDirectory { dir in
        let file = dir.appendingPathComponent("stdout.log")
        try Data((1...1000).map { "line \($0)" }.joined(separator: "\n\n").utf8).write(to: file)
        let whole = Simulator.tail(file.path, count: 2)
        #expect(whole.lines == ["line 999", "line 1000"] && !whole.cut)
        // The last 25 bytes start inside "line 998": that partial line is dropped.
        let window = Simulator.tail(file.path, count: 100, window: 25)
        #expect(window.lines == ["line 999", "line 1000"] && window.cut)
        #expect(Simulator.tail(file.path, count: 2, window: 25).cut == false)
        #expect(Simulator.tail(file.path, count: 5, window: 4).lines == ["…1000"])
        #expect(Simulator.tail(file.path, count: 5000).lines.count == 1000)
        #expect(Simulator.tail(nil, count: 5).lines.isEmpty)
        // Noise does not use up the lines asked for, and a bad byte does not lose the log.
        try (Data("a\n".utf8) + Data([0xFF]) + Data("b\nIOSurfaceClientSetSurfaceNotify failed\n".utf8)).write(to: file)
        #expect(Simulator.tail(file.path, count: 2).lines == ["a", "\u{FFFD}b"])
    }
}
