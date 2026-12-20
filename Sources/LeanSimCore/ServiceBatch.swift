import Foundation

/// launchctl changes for one apply or reset. The simulator runtime has no /bin/sh, and
/// its launchctl reads no commands from stdin, so every change is its own
/// `simctl spawn`; they run concurrently, each label's actions in order.
struct ServiceBatch {
    var enable: [String] = []
    var disable: [String] = []
    var bootout: [String] = []
    /// Not loaded, so there is nothing to boot out.
    var disableOnly: [String] = []
    var labels: [String] { enable + disable + bootout + disableOnly }

    struct Step: Equatable, Sendable {
        let label: String
        let actions: [String]
    }

    func steps() throws -> [Step] {
        // Includes labels read from device defaults, not just the profile.
        try Profile.validate(labels)
        return enable.map { Step(label: $0, actions: ["enable"]) }
            + disable.map { Step(label: $0, actions: ["disable", "bootout"]) }
            + bootout.map { Step(label: $0, actions: ["bootout"]) }
            + disableOnly.map { Step(label: $0, actions: ["disable"]) }
    }

    struct Failure: Equatable, Sendable {
        let label, action: String
        let code: Int
    }

    /// Runs every step; a failing action stops only its own label.
    static func perform(_ steps: [Step], _ run: @Sendable (String, String) -> Int) -> [Failure] {
        parallelMap(steps) { step -> Failure? in
            for action in step.actions {
                let code = run(action, step.label)
                if code != 0 { return Failure(label: step.label, action: action, code: code) }
            }
            return nil
        }.compactMap { $0 }
    }
}
