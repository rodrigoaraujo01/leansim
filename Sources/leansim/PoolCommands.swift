import ArgumentParser
import Foundation
import LeanSimCore

private func progress(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

struct DeviceKind: ParsableArguments {
    @Option(help: "Device type name, e.g. \"iPhone 18 Pro\".") var model: String
    @Option(help: "Runtime identifier, e.g. com.apple.CoreSimulator.SimRuntime.iOS-27-3.") var runtime: String
    @Option(help: "A profile category or single service (com.apple.healthd or healthd) kept enabled. Repeat for each.") var enable: [String] = []
}

struct TemplateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "template", abstract: "Primed lean devices that pool slots are made from.",
        subcommands: [Create.self, List.self, Delete.self])

    struct Create: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create, strip and prime a template (about 6 minutes), then shut it down.")
        @OptionGroup var kind: DeviceKind
        @Option(help: "Path to profile JSON.") var profile: String
        @Option(help: "safe or aggressive (includes safe).") var tier = "aggressive"
        @Flag(help: "Prime a replacement and retire the current template without deleting its devices.") var refresh = false
        @Option(help: "Language and region of the template and its slots, e.g. en-US. Default: the refreshed template's, or the Mac's.") var locale: String?
        @Option(help: "Seconds to let first-run work settle.") var prime = 300.0
        @OptionGroup var output: OutputOptions
        func run() throws {
            guard let tier = Tier(rawValue: tier) else { throw ValidationError("Expected safe or aggressive.") }
            let template = try Xcode().createTemplate(model: kind.model, runtime: kind.runtime, profile: profile,
                                                      tier: tier, enable: kind.enable, locale: locale, prime: prime, refresh: refresh, progress: progress)
            try output.printResult(template, human: "\(template.name)  \(template.udid)")
        }
    }

    struct List: ParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() throws {
            let templates = try Xcode().poolStatus().templates
            try output.printResult(templates, human: templates.isEmpty ? "No templates." : templates.map {
                "\($0.name)  \($0.udid)  \($0.tier.rawValue)  \($0.profile)" + ($0.locale.map { "  \($0)" } ?? "") + ($0.retired == true ? "  retired" : "")
            }.joined(separator: "\n"))
        }
    }

    struct Delete: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a template and its idle slots.")
        @OptionGroup var target: Target
        func run() throws {
            let deleted = try Xcode().deleteTemplate(target.device)
            try target.output.printResult(["deleted": deleted], human: "Deleted \(deleted.joined(separator: ", "))")
        }
    }
}

struct PoolCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pool", abstract: "Lend lean devices to agents.",
        discussion: "State lives in ~/Library/Application Support/leansim/pool.json (LEANSIM_STATE_DIR overrides).",
        subcommands: [Acquire.self, Release.self, List.self, Prewarm.self, Settle.self])

    struct Acquire: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Boot a lean device from a template: an idle slot (~20 s) or a new one (~70 s).")
        @OptionGroup var kind: DeviceKind
        @Option(help: "Language and region for this session, e.g. en-US. Default: the template's. A change makes a device with widgets enabled hold several GB until it reboots, so prefer template create --locale.") var locale: String?
        @Option(help: "Who holds the device.") var owner = ProcessInfo.processInfo.environment["USER"] ?? "cli"
        @OptionGroup var output: OutputOptions
        func run() throws {
            let session = try Xcode().acquire(model: kind.model, runtime: kind.runtime, enable: kind.enable, locale: locale, owner: owner)
            try output.printResult(session, human: session.summary)
        }
    }

    struct Release: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Shut a pool device down and reset it from its template.")
        @OptionGroup var target: Target
        @Flag(help: "Delete the slot instead of keeping it idle.") var delete = false
        @Flag(help: "Return once shut down; reset and settle in a detached process.") var background = false
        func run() throws {
            let session = try Xcode().release(target.device, delete: delete, deferSettle: background)
            if background && !delete { try PoolStore().spawnSettle(executable: CommandLine.executablePath) }
            try target.output.printResult(session, human: session.summary)
        }
    }

    struct List: ParsableCommand {
        @Flag(help: "Measure booted slots (a few seconds each).") var memory = false
        @OptionGroup var output: OutputOptions
        func run() throws {
            let sessions = try Xcode().poolStatus(measure: memory).sessions
            let free = HostMemory.level.map { "\($0)% of memory available" } ?? "Memory availability unknown"
            try output.printResult(sessions, human: ((sessions.isEmpty ? ["No slots."] : sessions.map(\.summary)) + [free]).joined(separator: "\n"))
        }
    }

    struct Settle: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Reset and settle idle slots released with --background (run for you).")
        func run() throws {
            let done = try Xcode().settlePending()
            print("\(ISO8601DateFormatter().string(from: Date())) settled \(done.count): \(done.joined(separator: ", "))")
        }
    }

    struct Prewarm: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create idle slots ahead of time, one at a time (~70 s each).")
        @OptionGroup var kind: DeviceKind
        @Option(help: "Idle slots to have ready.") var count = 1
        @OptionGroup var output: OutputOptions
        func run() throws {
            let made = try Xcode().prewarm(model: kind.model, runtime: kind.runtime, enable: kind.enable,
                                           count: count, progress: progress)
            try output.printResult(made, human: made.isEmpty ? "Already \(count) idle." : made.map(\.summary).joined(separator: "\n"))
        }
    }
}

extension CommandLine {
    /// This binary's absolute path, for spawning itself.
    static var executablePath: String {
        Bundle.main.executablePath ?? URL(fileURLWithPath: arguments[0]).standardizedFileURL.path
    }
}

struct CheckpointCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "checkpoint", abstract: "Save a device's state under a name, to restore later.",
        discussion: """
        A checkpoint is an APFS clone of the device's data directory, kept under the state directory \
        (LEANSIM_STATE_DIR, default ~/Library/Application Support/leansim) per UDID. A booted device is shut \
        down for the copy and booted again. Restore replaces current data. Relaunch apps after the cold boot. \
        Pool release and leansim delete remove a device's checkpoints.
        """,
        subcommands: [Save.self, List.self, Delete.self], defaultSubcommand: Save.self)

    struct Save: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Save a checkpoint (~1 s, plus a boot if the device was booted).")
        @OptionGroup var target: Target
        @Argument(help: "Checkpoint name: letters, digits, '.', '_' or '-'.") var name: String
        @Flag(help: "Overwrite a checkpoint of the same name.") var replace = false
        @Flag(help: "Leave the device shut down afterwards.") var noBoot = false
        func run() throws {
            let result = try Xcode().simulator(target.device).checkpoint(name, replace: replace, boot: noBoot ? false : nil)
            try target.output.printResult(result, human: result.summary)
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List a device's checkpoints, or every device's.")
        @Argument(help: "Exact simulator name or UDID.") var device: String?
        @OptionGroup var output: OutputOptions
        func run() throws {
            let store = CheckpointStore()
            let checkpoints: [Checkpoint]
            if let device {
                checkpoints = try store.list(udid: Xcode().simulator(device).udid)
            } else {
                checkpoints = try store.devices().flatMap { try store.list(udid: $0) }
            }
            let formatter = ISO8601DateFormatter()
            try output.printResult(checkpoints, human: checkpoints.isEmpty ? "No checkpoints." : checkpoints.map {
                "\($0.device)  \($0.name)  \(formatter.string(from: $0.created))"
            }.joined(separator: "\n"))
        }
    }

    struct Delete: ParsableCommand {
        @OptionGroup var target: Target
        @Argument var name: String
        func run() throws {
            let udid = try Xcode().simulator(target.device).udid
            try CheckpointStore().delete(udid: udid, name: name)
            try target.output.printResult(["deleted": name, "udid": udid], human: "Deleted \(name) on \(udid)")
        }
    }
}

struct RestoreCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restore", abstract: "Put a device back to a checkpoint and boot it.")
    @OptionGroup var target: Target
    @Argument var name: String
    @Flag(help: "Leave the device shut down.") var noBoot = false
    func run() throws {
        let result = try Xcode().simulator(target.device).restore(name, boot: !noBoot)
        try target.output.printResult(result, human: result.summary)
    }
}
