import Foundation

extension AXe {
    public func uiTree(timeout: Double = 30) throws -> Data {
        try describe(timeout: timeout).data
    }

    public func uiTreeObject(timeout: Double) throws -> Any { try describe(timeout: timeout).object }

    /// Runs AXe and parses its output once.
    private func describe(timeout: Double) throws -> (data: Data, object: Any) {
        let output = try command.run(["describe-ui", "--udid", udid], timeout: timeout)
        do { return (output.data, try JSONSerialization.jsonObject(with: output.data)) }
        catch { throw LeanSimError.malformed(tool: "axe describe-ui", reason: error.localizedDescription, stderr: output.stderr) }
    }
}

extension InputDriver {
    /// Match only accessible text and identifiers, never unrelated tree metadata.
    public func waitFor(text: String? = nil, id: String? = nil, timeout: Double = 10) throws {
        guard (text == nil) != (id == nil), !(text ?? id ?? "").isEmpty, timeout.isFinite, timeout > 0 else {
            throw LeanSimError.invalid("Provide text or id and a positive timeout in seconds.")
        }
        func matches(_ object: Any) -> Bool {
            if let array = object as? [Any] { return array.contains(where: matches) }
            guard let node = object as? [String: Any] else { return false }
            if let id, ["AXUniqueId", "AXIdentifier", "identifier", "id"].contains(where: { node[$0] as? String == id }) {
                return true
            }
            if let text, ["AXLabel", "AXValue", "label", "value", "title"].contains(where: {
                (node[$0] as? String)?.localizedCaseInsensitiveContains(text) == true
            }) { return true }
            return node.values.contains(where: matches)
        }
        try waitForTree(timeout: timeout, matches: matches)
    }

    func waitForTree(timeout: Double, matches: (Any) -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var diagnostic = "Element not found."
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw LeanSimError.timedOut(tool: "wait_for", stderr: diagnostic) }
            do {
                if matches(try uiTreeObject(timeout: min(10, remaining))) { return }
                diagnostic = "Element not found."
            } catch LeanSimError.timedOut(let tool, let stderr) {
                // Keep the overall deadline even when one AXe invocation hangs.
                diagnostic = "\(tool) timed out. \(stderr)"
            } catch LeanSimError.command(_, _, let stderr)
                where stderr.contains("Timed out creating the simulator remote automation session") {
                // AXe can race the simulator's automation service just after bootstatus.
                diagnostic = stderr
            }
            Thread.sleep(forTimeInterval: max(0, min(0.25, deadline - ProcessInfo.processInfo.systemUptime)))
        }
    }
}
