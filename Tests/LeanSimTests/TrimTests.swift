import Foundation
import Testing
@testable import LeanSimCore

@Test func bisectAndResume() throws {
    var search = Bisect(["a", "b", "c", "d", "e", "f", "g"])
    let home = Bisect.Failure(check: "home", reason: "no icons")
    let widget = Bisect.Failure(check: "widget", reason: "missing")
    func smoke(_ labels: [String]) -> Bisect.Failure? {
        if labels.contains("a") || labels.contains("f") { return home }
        if labels.contains("b") && labels.contains("e") { return widget }
        return nil
    }
    while let trial = search.next {
        search.record(smoke(trial))
        search = try JSONDecoder().decode(Bisect.self, from: JSONEncoder().encode(search))
    }
    #expect(search.accepted == ["b", "c", "d", "g"])
    #expect(search.rejected == ["a": home, "e": widget, "f": home])
    #expect(smoke(search.accepted) == nil)
}

@Test func wholeBatchAndEmptyBatch() {
    #expect(Bisect([]).next == nil)
    var search = Bisect(["a", "b"])
    search.record(nil)
    #expect(search.next == nil)
    #expect(search.accepted == ["a", "b"])
}

@Test func dropAbsentLabels() {
    var search = Bisect(["a", "b", "c", "d"])
    search.record(.init(check: "x", reason: "y"))   // split into [a, b] and [c, d]
    search.drop(["b", "d"])
    #expect(search.pending == [["c"], ["a"]])
    #expect(search.absent == ["b", "d"])
}
