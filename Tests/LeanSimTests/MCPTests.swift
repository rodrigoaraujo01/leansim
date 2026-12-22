import Foundation
import MCP
import Testing
@testable import LeanSimCore
@testable import LeanSimMCP

private struct FakeDriver: InputDriver {
    func send(_ input: Input) throws {
        switch input {
        case .tap(.point(12, 5.5)), .press(.point(12, 5.5), seconds: 1.5): return
        default: throw LeanSimError.invalid("Unexpected input")
        }
    }
    func uiTree(timeout: Double) throws -> Data { Data("[]".utf8) }
}

@Test func dispatch() throws {
    try withDirectory { dir in
        let command = dir.appendingPathComponent("xcrun")
        let script = """
        #!/bin/sh
        test "$DEVELOPER_DIR" = "/fake/Xcode" || exit 1
        case "$1 $2" in
            'simctl list') cat "\(fixture.path)" ;;
            'simctl launch') shift 2; while case "$1" in --*) true ;; *) false ;; esac; do shift; done
                echo "$1 $2 $3 $SIMCTL_CHILD_TEST" ;;
            *) exit 1 ;;
        esac
        """
        try script.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        // Launch records go to the state directory.
        setenv("LEANSIM_STATE_DIR", dir.appendingPathComponent("state").path, 1)
        let xcode = Xcode(developerDir: "/fake/Xcode", executable: command.path)
        let store = PoolStore(directory: dir.appendingPathComponent("state"))
        let dispatcher = Dispatcher(xcode: xcode, driver: { _ in FakeDriver() },
                                    screens: ScreenCache(directory: dir.appendingPathComponent("screens")), store: store)
        // Without --allow-any-device, a simulator leansim did not create is off limits.
        let refused = dispatcher.call("launch", ["device": "Unique", "bundle": "a.b"])
        #expect(refused.isError == true)
        #expect("\(refused.content)".contains("leansim adopt"))
        #expect(dispatcher.call("launch", ["device": "Unique", "bundle": "../../x"]).isError == true)
        try store.markManaged("bb000000-0000-0000-0000-000000000002")
        let result = dispatcher.call("launch", ["device": "Unique", "bundle": "a.b", "args": ["-test"],
                                                "env": ["TEST": "value"]])
        #expect(result.content == [.text(text: "launched BB000000-0000-0000-0000-000000000002 a.b -test value\nUnknown app · 0×0",
                                         annotations: nil, _meta: nil)])
        #expect(dispatcher.call("tap", ["device": "Unique", "x": 12, "y": 5.5]).isError == false)
        #expect(dispatcher.call("tap", ["device": "Unique", "x": 12, "y": 5.5, "hold": 1.5]).isError == false)
        for hold: Value in [0, 11, "long"] {
            #expect(dispatcher.call("tap", ["device": "Unique", "x": 12, "y": 5.5, "hold": hold]).isError == true)
        }
        #expect(dispatcher.call("tap", ["device": "Unique", "id": "a", "label": "b"]).isError == true)
        #expect(dispatcher.call("ui_tree", ["device": "Unique"]).content == [.text(text: "[]", annotations: nil, _meta: nil)])
        #expect(dispatcher.call("delete", ["device": "Twin"]).isError == true)
        #expect(dispatcher.call("boot", [:]).isError == true)
        #expect(dispatcher.call("set_locale", ["device": "Unique"]).isError == true)
        // Both spellings of a locale pass; what is missing is the template.
        func acquire(_ locale: String) -> String {
            "\(dispatcher.call("acquire", ["model": "m", "runtime": "r", "owner": "o", "locale": .string(locale)]).content)"
        }
        #expect(acquire("en_US") == acquire("en-US") && acquire("en-US").contains("No template"))
        #expect(!acquire("English (US)").contains("No template"))
        #expect(dispatcher.call("launch", ["device": "Unique", "bundle": "a.b", "env": ["x": 5]]).isError == true)
        #expect(dispatcher.call("memory", ["device": "Unique"]).isError == true)
        // The same device under --allow-any-device, and an unmanaged one.
        #expect(dispatcher.call("ui_tree", ["device": "AA000000-0000-0000-0000-000000000001"]).isError == true)
        var open = dispatcher
        open.allowAnyDevice = true
        #expect(open.call("ui_tree", ["device": "AA000000-0000-0000-0000-000000000001"]).isError == false)
    }
}

// It boots through the real admission check, which refuses while this Mac is short of memory.
@Test(.enabled(if: HostMemory.pressure == 1, "Needs normal host memory pressure"))
func createProfiledDeviceAndReset() throws {
    try withDirectory { dir in
        let command = dir.appendingPathComponent("xcrun")
        let profile = dir.appendingPathComponent("profile.json")
        let script = """
        #!/bin/sh
        cd "\(dir.path)" || exit 1
        echo "$@" >>calls
        case "$2" in
          create) echo AA000000-0000-0000-0000-000000000001 ;;
          list) cat "\(fixture.path)" ;;
          bootstatus|shutdown|delete) exit 0 ;;
          spawn)
            case "$4 $5" in
              'defaults read') test -e "$7" && cat "$7" || { echo 'Domain not found' >&2; exit 1; } ;;
              'defaults write') echo "$9" >"$7" ;;
              'launchctl list') printf 'PID Status Label\\n123 0 safe\\n- 0 extra\\n' ;;
              'launchctl print-disabled')
                echo '"outside" => disabled'
                test ! -e safe || echo '"safe" => disabled'
                test ! -e extra || echo '"extra" => disabled' ;;
              'launchctl disable') echo "launchctl disable $6" >>calls; touch "${6##*/}" ;;
              'launchctl bootout') echo "launchctl bootout $6" >>calls ;;
              'launchctl enable')
                echo "launchctl enable $6" >>calls
                if test -e fail-extra && test "$6" = system/extra; then exit 7; fi
                rm "${6##*/}" ;;
              *) exit 1 ;;
            esac ;;
          *) exit 1 ;;
        esac
        """
        try script.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
        let json = #"""
        {"runtime":"\#(runtime)","tiers":{"safe":["safe","outside"],"aggressive":["extra","absent"]},
         "categories":{"files":{"description":"Files","labels":["safe"]},
                       "widgets":{"description":"Widgets","labels":["extra","outside","absent"]}}}
        """#
        try json.write(to: profile, atomically: true, encoding: .utf8)
        let xcode = Xcode(developerDir: "/fake/Xcode", executable: command.path)
        let dispatcher = Dispatcher(xcode: xcode, store: PoolStore(directory: dir.appendingPathComponent("state")))
        let args: [String: Value] = ["device": "test", "model": "iphone", "runtime": .string(runtime),
                                     "profile": .string(profile.path), "tier": "aggressive", "enable": ["widgets"]]
        let categories = dispatcher.call("profile", ["action": "categories", "profile": .string(profile.path)])
        #expect(categories.isError == false)
        #expect(dispatcher.call("profile", ["action": "apply", "profile": .string(profile.path)]).isError == true)
        #expect(dispatcher.call("profile", ["action": "apply", "device": "test", "enable": [1]]).isError == true)
        let response = dispatcher.call("create_lean_device", args)
        #expect(response.isError == false)
        let sim = try xcode.simulator("AA000000-0000-0000-0000-000000000001")
        #expect(try sim.profileStatus().managed == ["safe"])
        #expect(try sim.profileStatus().enabled == ["widgets"])
        let apply = dispatcher.call("profile", ["action": "apply", "device": .string(sim.udid),
                                     "profile": .string(profile.path), "tier": "aggressive", "enable": ["files"]])
        #expect(apply.isError == false)
        let current = try sim.profileStatus()
        #expect(current.managed == ["extra"])
        #expect(current.enabled == ["files"])
        #expect(current.summary.contains("2 disabled · files enabled"))
        let settings = try Profile(path: profile.path)
        #expect(throws: LeanSimError.self) { try sim.apply(settings, enable: ["unknown"]) }
        let restored = try sim.apply(settings, tier: .safe, enable: ["widgets", "files", "files"])
        #expect(restored.disabled == ["outside"])
        #expect(restored.enabled == ["files", "widgets"])
        let reapplied = try sim.apply(settings, tier: .aggressive)
        #expect(reapplied.enabled.isEmpty)
        #expect(reapplied.managed == ["extra", "safe"])
        #expect(reapplied.notFound == ["absent"])
        #expect(dispatcher.call("profile", ["action": "status", "device": .string(sim.udid)]).isError == false)
        #expect(dispatcher.call("profile", ["action": "reset", "device": .string(sim.udid)]).isError == false)
        let status = try sim.profileStatus()
        #expect(status.managed.isEmpty)
        #expect(status.disabled == ["outside"])
        let calls = try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8)
        #expect(calls.contains("launchctl disable system/extra"))
        #expect(calls.contains("launchctl bootout system/safe"))
        #expect(!calls.contains("/bin/sh"))
        #expect(calls.contains("simctl shutdown"))
        #expect(!calls.contains("enable system/outside"))
        #expect(calls.contains("disable system/absent"))  // not loaded yet: disabled for when it loads
        _ = try sim.apply(settings, enable: ["widgets"])
        #expect(try sim.resetProfile().enabled.isEmpty)

        // A failed enable must not prevent other jobs from being restored.
        _ = try sim.apply(settings, tier: .aggressive)
        let marker = dir.appendingPathComponent("fail-extra")
        try Data().write(to: marker)
        do {
            _ = try sim.resetProfile()
            Issue.record("Expected a failed reset")
        } catch LeanSimError.invalid(let message) {
            #expect(message.contains("enable extra exited 7"))
        }
        #expect(try sim.profileStatus().managed == ["extra"])
        try FileManager.default.removeItem(at: marker)
        #expect(try sim.resetProfile().disabled == ["outside"])
    }
}
