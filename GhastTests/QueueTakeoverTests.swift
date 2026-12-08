import Testing
import Foundation
@testable import Ghast

@Suite struct QueueTakeoverTests {
    // MARK: Variable name

    @Test("the name is uppercased and every character outside A-Z, 0-9 and _ becomes _")
    func sanitises() {
        #expect(QueueTakeoverVariable.name(for: "mac-vm.1") == "GHAST_QUEUE_MAC_VM_1")
        #expect(QueueTakeoverVariable.name(for: "dionysus_arm64") == "GHAST_QUEUE_DIONYSUS_ARM64")
        #expect(QueueTakeoverVariable.name(for: "café vm") == "GHAST_QUEUE_CAF__VM")
    }

    @Test("a short name gets no hash")
    func shortNameNoHash() {
        let name = QueueTakeoverVariable.name(for: "mac-vm")
        #expect(name == "GHAST_QUEUE_MAC_VM")
    }

    @Test("two long names that differ only in the last character get different names, both within the limit")
    func longNamesStayDistinct() {
        let base = String(repeating: "a", count: 149)
        let first = QueueTakeoverVariable.name(for: base + "x")
        let second = QueueTakeoverVariable.name(for: base + "y")

        #expect(first != second)
        #expect(first.count <= QueueTakeoverVariable.maxLength)
        #expect(second.count <= QueueTakeoverVariable.maxLength)
        #expect(first.hasPrefix("GHAST_QUEUE_AAAA"))
    }

    @Test("a name that sanitises to exactly the limit is kept whole")
    func exactLimit() {
        let runner = String(repeating: "b", count: QueueTakeoverVariable.maxLength - "GHAST_QUEUE_".count)
        let name = QueueTakeoverVariable.name(for: runner)
        #expect(name == "GHAST_QUEUE_" + runner.uppercased())
    }

    // MARK: Payload

    @Test("a v1 payload parses and round-trips")
    func parsesV1() throws {
        let id = UUID()
        let request = QueueTakeoverRequest(requestId: id, requester: "Apollo")
        let parsed = try #require(QueueTakeoverRequest.parse(request.encoded()))
        #expect(parsed == request)
        #expect(parsed.v == 1)
        #expect(QueueTakeoverRequest.parse(#"{"v":1,"requestId":"\#(id.uuidString)","requester":"Apollo"}"#) == request)
    }

    @Test("a payload with another version, bad JSON or no requestId is rejected", arguments: [
        #"{"v":2,"requestId":"6F9619FF-8B86-D011-B42D-00C04FC964FF","requester":"Apollo"}"#,
        "not json",
        "",
        #"{"v":1,"requester":"Apollo"}"#,
        #"{"v":1,"requestId":"nope","requester":"Apollo"}"#,
    ])
    func rejects(value: String) {
        #expect(QueueTakeoverRequest.parse(value) == nil)
    }

    // MARK: Note

    @Test("the notes read as the spec words them")
    func noteText() {
        #expect(QueueTakeoverNote.noResponse.text == "Couldn't take over: the other Mac didn't respond. It may be asleep or running an older Ghast.")
        #expect(QueueTakeoverNote.askFailed(reason: "Forbidden").text == "Couldn't ask the other Mac: Forbidden")
    }
}
