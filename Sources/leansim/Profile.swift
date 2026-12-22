import ArgumentParser
import LeanSimCore

struct ProfileCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "profile", abstract: "Manage launchd overrides on a booted simulator.",
        subcommands: [Apply.self, Categories.self, Reset.self, Status.self])

    struct Apply: ParsableCommand {
        @OptionGroup var target: Target
        @Option(help: "Path to profile JSON.") var profile: String
        @Option(help: "safe or aggressive (includes safe).") var tier = "safe"
        @Option(help: "Keep a category or a single service (com.apple.healthd) enabled. Repeat for each. Reboot to reload previously removed jobs.")
        var enable: [String] = []

        func run() throws {
            guard let tier = Tier(rawValue: tier) else { throw ValidationError("Expected safe or aggressive.") }
            let result = try Xcode().simulator(target.device).apply(Profile(path: profile), tier: tier, enable: enable)
            try target.output.printResult(result, human: result.summary)
        }
    }

    struct Categories: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List features available with profile apply --enable.")
        @Option(help: "Path to profile JSON.") var profile: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let categories = try Profile(path: profile).categories
            let lines = categories.sorted { $0.key < $1.key }.map { name, category in
                "\(name) (\(category.labels.count))  \(category.description)"
            }
            try output.printResult(categories, human: lines.isEmpty ? "No categories." : lines.joined(separator: "\n"))
        }
    }

    struct Reset: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Enable managed services. Reboot to reload them. Defaults are unchanged.")
        @OptionGroup var target: Target
        func run() throws {
            let result = try Xcode().simulator(target.device).resetProfile()
            try target.output.printResult(result, human: result.summary)
        }
    }

    struct Status: ParsableCommand {
        @OptionGroup var target: Target
        func run() throws {
            let result = try Xcode().simulator(target.device).profileStatus()
            try target.output.printResult(result, human: result.summary)
        }
    }
}

struct HomeScreen: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "home-screen", abstract: "Edit a shut-down simulator's Home Screen.",
        subcommands: [Clear.self])

    struct Clear: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove every widget from the Home Screen and the Today view. The device must be shut down.")
        @OptionGroup var target: Target
        func run() throws {
            let removed = try Xcode().simulator(target.device).removeHomeScreenWidgets()
            try target.output.printResult(["removed": removed], human: "Removed \(removed) widgets.")
        }
    }
}
