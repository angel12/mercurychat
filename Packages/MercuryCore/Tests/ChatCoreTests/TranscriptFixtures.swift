import Foundation
import MercuryKit
import Testing

@testable import ChatCore

func json(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) -> JSONValue {
    do { return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
    catch {
        Issue.record(error, sourceLocation: sourceLocation)
        return .null
    }
}

func transcriptRows(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) -> [TranscriptMessage] {
    guard let rows = json(text, sourceLocation: sourceLocation).arrayValue else {
        Issue.record("Expected an array of transcript messages", sourceLocation: sourceLocation)
        return []
    }
    let messages = rows.compactMap(TranscriptMessage.init(json:))
    #expect(messages.count == rows.count, sourceLocation: sourceLocation)
    return messages
}

func event(_ type: String, _ payload: String = "{}", admission: String? = nil) -> GatewayEvent {
    GatewayEvent(type: type, sessionID: "ab12cd34", payload: json(payload), admissionID: admission)
}

@MainActor func users(_ store: TranscriptStore) -> [UserMessage] {
    store.items.compactMap { if case .user(let m) = $0 { return m } else { return nil } }
}

@MainActor func replies(_ store: TranscriptStore) -> [AssistantMessage] {
    store.items.compactMap { if case .assistant(let m) = $0 { return m } else { return nil } }
}
