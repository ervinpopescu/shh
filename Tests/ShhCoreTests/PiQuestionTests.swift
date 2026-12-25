import Foundation
import ShhCore
import Testing

struct PiQuestionTests {
    @Test func parsesBoundedStatusAndRejectsBadPayloads() throws {
        let instance = String(repeating: "a", count: 16)
        let request = String(repeating: "b", count: 16)
        let json =
            #"{"v":1,"instance":"\#(instance)","request":{"id":"\#(request)","question":"Pick","options":["One","Two"]}}"#
        guard
            case .pending(let parsed) = try PiQuestionStatus.parse(
                Data(json.utf8), expectedInstance: instance)
        else {
            Issue.record("Expected pending request")
            return
        }
        #expect(parsed.question == "Pick")
        #expect(throws: PiQuestionError.malformedResponse) {
            try PiQuestionStatus.parse(
                Data(repeating: 65, count: 16_385), expectedInstance: instance)
        }
        #expect(throws: PiQuestionError.invalidRequest) {
            try PiQuestionRequest(id: request, question: "Q", options: ["only"])
        }
        #expect(throws: PiQuestionError.invalidRequest) {
            try PiQuestionRequest(id: request, question: "Q", options: ["\u{200D}", "Two"])
        }
        #expect(throws: PiQuestionError.invalidRequest) {
            try PiQuestionRequest(id: request, question: "\u{200B} ", options: ["One", "Two"])
        }
    }

    @Test func stripsTerminalControlSequencesFromUntrustedText() throws {
        let request = try PiQuestionRequest(
            id: String(repeating: "r", count: 16),
            question:
                "\u{001B}[31mChoose\u{001B}[0m "
                + "\u{001B}]8;;https://example.test\u{001B}\\linked label"
                + "\u{001B}]8;;\u{001B}\\\u{001B}]0;hidden title\u{0007}",
            options: ["\u{001B}[2JFirst", "Second\u{0007}"])
        #expect(request.question == "Choose linked label")
        #expect(request.options == ["First", "Second"])
    }

    @Test func preservesZeroWidthJoinerSoDistinctEmojiChoicesStayDistinct() throws {
        let joined = "👩\u{200D}💻"
        let unjoined = "👩💻"
        let request = try PiQuestionRequest(
            id: String(repeating: "z", count: 16),
            question: "Pick \(joined)",
            options: [joined, unjoined])
        #expect(request.options == [joined, unjoined])
        #expect(request.options[0] != request.options[1])
    }

    @Test func commandsValidateIdentifiersAndContainNoQuestionText() throws {
        let instance = String(repeating: "i", count: 16)
        let request = String(repeating: "r", count: 16)
        #expect(
            try PiQuestionStatus.statusCommand(instance: instance)
                == "shh-pi-bridge status '\(instance)'")
        #expect(
            try PiQuestionStatus.answerCommand(instance: instance, request: request, index: 1)
                == "shh-pi-bridge answer '\(instance)' '\(request)' 1")
        for suffix in ["\n", "\r\n"] {
            #expect(throws: PiQuestionError.invalidID) {
                try PiQuestionStatus.statusCommand(instance: instance + suffix)
            }
            #expect(throws: PiQuestionError.invalidCommand) {
                try PiQuestionStatus.answerCommand(
                    instance: instance + suffix, request: request, index: 1)
            }
            #expect(throws: PiQuestionError.invalidCommand) {
                try PiQuestionStatus.answerCommand(
                    instance: instance, request: request + suffix, index: 1)
            }
        }
        #expect(throws: PiQuestionError.invalidCommand) {
            try PiQuestionStatus.answerCommand(instance: instance, request: request, index: 4)
        }
    }

    @Test func parsesBoundedVersionedAnswerResponses() throws {
        #expect(
            try PiQuestionAnswer.parse(Data(#"{"v":1,"result":"accepted"}"#.utf8))
                == .accepted)
        #expect(
            try PiQuestionAnswer.parse(Data(#"{"v":1,"result":"stale"}"#.utf8)) == .stale)
        #expect(
            try PiQuestionAnswer.parse(Data(#"{"v":1,"result":"invalid"}"#.utf8))
                == .invalid)
        #expect(
            try PiQuestionAnswer.parse(Data(#"{"v":2,"result":"accepted"}"#.utf8))
                == .versionMismatch)
        #expect(throws: PiQuestionError.malformedResponse) {
            try PiQuestionAnswer.parse(Data(#"{"v":1,"result":"unknown"}"#.utf8))
        }
        #expect(throws: PiQuestionError.malformedResponse) {
            try PiQuestionAnswer.parse(Data(repeating: 65, count: 16_385))
        }
    }

    @Test func demoBridgeFixtureProvidesAndConsumesOneQuestion() async throws {
        let connection = DemoSSHConnection()
        let instance = DemoSSHConnection.demoPiInstanceID
        let statusCommand = try PiQuestionStatus.statusCommand(instance: instance)
        let first = try await connection.executeCommand(statusCommand)
        guard
            case .pending(let request) = try PiQuestionStatus.parse(
                Data(first.stdout.utf8), expectedInstance: instance)
        else {
            Issue.record("Expected demo question")
            return
        }
        let answerCommand = try PiQuestionStatus.answerCommand(
            instance: instance, request: request.id, index: 1)
        let answer = try await connection.executeCommand(answerCommand)
        #expect(answer.stdout == #"{"v":1,"result":"accepted"}"#)
        let after = try await connection.executeCommand(statusCommand)
        #expect(
            try PiQuestionStatus.parse(Data(after.stdout.utf8), expectedInstance: instance) == .idle
        )
    }

}
