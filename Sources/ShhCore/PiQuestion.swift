import Foundation

public struct PiQuestionRequest: Equatable, Sendable {
    public let id: String
    public let question: String
    public let options: [String]

    public init(id: String, question: String, options: [String]) throws {
        let question = Self.plainText(question)
        let options = options.map(Self.plainText)
        guard Self.isValidID(id), question.count <= 1_000,
            Self.hasVisibleContent(question),
            options.count >= 2, options.count <= 4,
            options.allSatisfy({ $0.count <= 200 && Self.hasVisibleContent($0) })
        else { throw PiQuestionError.invalidRequest }
        self.id = id
        self.question = question
        self.options = options
    }

    private static func hasVisibleContent(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && scalar.properties.generalCategory != .format
        }
    }

    private static func plainText(_ value: String) -> String {
        value.replacingOccurrences(
            of: "\\u001B(?:\\[[0-?]*[ -/]*[@-~]"
                + "|\\][\\s\\S]*?(?:\\u0007|\\u001B\\\\)"
                + "|[PX^_][^\\u001B]*\\u001B\\\\)",
            with: "",
            options: .regularExpression
        )
        .unicodeScalars
        .filter { scalar in
            !(scalar.value <= 0x1F || (scalar.value >= 0x7F && scalar.value <= 0x9F))
        }
        .map(String.init)
        .joined()
    }

    public static func isValidID(_ value: String) -> Bool {
        (16...64).contains(value.utf8.count)
            && value.utf8.allSatisfy {
                ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
                    || ($0 >= 48 && $0 <= 57) || $0 == 95 || $0 == 45
            }
    }
}

public enum PiQuestionStatus: Equatable, Sendable {
    case unavailable
    case versionMismatch
    case idle
    case pending(PiQuestionRequest)

    public static func parse(_ data: Data, expectedInstance: String) throws -> PiQuestionStatus {
        guard data.count <= 16_384,
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw PiQuestionError.malformedResponse }
        guard object["v"] as? Int == 1 else { return .versionMismatch }
        guard object["instance"] as? String == expectedInstance,
            let requestValue = object["request"]
        else { throw PiQuestionError.malformedResponse }
        guard !(requestValue is NSNull) else { return .idle }
        guard let request = requestValue as? [String: Any],
            let id = request["id"] as? String,
            let question = request["question"] as? String,
            let options = request["options"] as? [String]
        else { throw PiQuestionError.malformedResponse }
        return .pending(try PiQuestionRequest(id: id, question: question, options: options))
    }

    public static func statusCommand(instance: String) throws -> String {
        guard PiQuestionRequest.isValidID(instance) else { throw PiQuestionError.invalidID }
        return "shh-pi-bridge status \(ShellQuoting.quote(instance))"
    }

    public static func answerCommand(instance: String, request: String, index: Int) throws -> String
    {
        guard PiQuestionRequest.isValidID(instance), PiQuestionRequest.isValidID(request),
            (0..<4).contains(index)
        else { throw PiQuestionError.invalidCommand }
        return
            "shh-pi-bridge answer \(ShellQuoting.quote(instance)) \(ShellQuoting.quote(request)) \(index)"
    }
}

public enum PiQuestionAnswer: Equatable, Sendable {
    case accepted
    case stale
    case invalid
    case versionMismatch

    public static func parse(_ data: Data) throws -> PiQuestionAnswer {
        guard data.count <= 16_384,
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let version = object["v"] as? Int
        else { throw PiQuestionError.malformedResponse }
        guard version == 1 else { return .versionMismatch }
        guard let result = object["result"] as? String else {
            throw PiQuestionError.malformedResponse
        }
        switch result {
        case "accepted": return .accepted
        case "stale": return .stale
        case "invalid": return .invalid
        default: throw PiQuestionError.malformedResponse
        }
    }
}

public enum PiQuestionError: Error, Equatable, Sendable {
    case invalidID
    case invalidRequest
    case invalidCommand
    case malformedResponse
}
