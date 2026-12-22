import Testing
@testable import LeanSimCore

@Test func memoryTree() throws {
    let ps = """
        1     0 /sbin/launchd
      100     1 launchd_sim /Users/x/Library/Developer/CoreSimulator/Devices/AAAA/data/var/run/launchd_bootstrap.plist
      101   100 /var/run/mnt/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/System/Library/CoreServices/SpringBoard.app/SpringBoard
      102   101 /var/run/mnt/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/usr/libexec/sharingd -launchd
      200     1 launchd_sim /Users/x/Library/Developer/CoreSimulator/Devices/BBBB/data/var/run/launchd_bootstrap.plist
      201   200 /var/run/mnt/other
    """
    let (pids, commands) = try FootprintMeter.tree(of: "AAAA", psOutput: ps)
    #expect(Set(pids) == [100, 101, 102])
    #expect(FootprintMeter.relativePath(commands[102]!) == "/usr/libexec/sharingd")
    #expect(throws: LeanSimError.self) { try FootprintMeter.tree(of: "CCCC", psOutput: ps) }
}

@Test func memoryParse() {
    let text = """
    ======================================================================
    SpringBoard [101]: 64-bit    Footprint: 168 MB (16384 bytes per page)
    ======================================================================
     144 MB      48 MB      47 MB       592 KB       6285    TOTAL
        phys_footprint: 170 MB
        phys_footprint_peak: 224 MB
    sharingd [102]: 64-bit    Footprint: 30 MB (16384 bytes per page)
        phys_footprint: 512 KB
    """
    let sizes = FootprintMeter.parse(text)
    #expect(sizes[101]?.name == "SpringBoard")
    #expect(sizes[101]?.footprint == 170 * 1_048_576)
    #expect(sizes[101]?.resident == 96 * 1_048_576)
    #expect(sizes[102]?.footprint == 512 * 1024)
    #expect(sizes[102]?.resident == nil)
}

@Test func psTimeParsing() {
    #expect(Simulator.seconds("0:01.50") == 1.5)
    #expect(Simulator.seconds("2:03.00") == 123)
    #expect(Simulator.seconds("1:00:00.00") == 3600)
    #expect(Simulator.seconds("1-00:00:01.00") == 86401)
}

@Test func incompleteSnapshotsCannotLookCheap() {
    let sample = FootprintMeter.Sample(name: "app", footprint: 123, resident: nil)
    #expect(!FootprintMeter.complete([1, 2], sizes: [1: sample]))
    #expect(!FootprintMeter.complete([1], sizes: [2: sample]))
    #expect(FootprintMeter.complete([1], sizes: [1: sample]))
    #expect(Simulator.cpuDelta(["gone": 120, "busy": 1], ["busy": 9, "new": 1]) == 9)
}
