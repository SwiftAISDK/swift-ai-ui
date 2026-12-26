import SwiftAIProvider

/// Builds a transcript from normalized events. A committed audio item reserves
/// its position even when transcription completes after the assistant responds.
public struct AIRealtimeEventReducer: Sendable {
    public private(set) var events: [AIRealtimeServerEvent] = []
    private var rows: [AIUIMessage] = []
    private var arguments: [String: String] = [:]
    private var calls: [String: (row: Int, name: String)] = [:]
    public var messages: [AIUIMessage] { rows.filter { !$0.parts.isEmpty } }

    public init() {}

    private mutating func row(id: String, role: MessageRole) -> Int {
        if let index = rows.lastIndex(where: { $0.id == id && $0.role == role }) { return index }
        rows.append(.init(id: id, role: role))
        return rows.count - 1
    }

    private mutating func text(_ response: String, _ key: String, delta: String? = nil, final: String? = nil) {
        let index = row(id: "assistant-" + response, role: .assistant)
        let position = rows[index].parts.lastIndex {
            if case .text(let part) = $0 { return part.id == key }
            return false
        }
        var part = AIUITextPart(id: key, text: "")
        if let position, case let .text(existing) = rows[index].parts[position] { part = existing }
        part.text = final ?? (part.text + (delta ?? ""))
        part.state = delta == nil ? .done : .streaming
        if let position { rows[index].parts[position] = .text(part) }
        else { rows[index].parts.append(.text(part)) }
    }

    /// A returned call is ready for client execution. Continuous events only
    /// enter the event history and leave the current turn unchanged.
    @discardableResult
    public mutating func receive(_ event: AIRealtimeServerEvent) -> AIToolCall? {
        events.append(event)
        switch event {
        case let .audioCommitted(item?, _, _):
            _ = row(id: "user-" + item, role: .user)
        case let .inputTranscriptionCompleted(item, transcript, _):
            let index = row(id: "user-" + item, role: .user)
            rows[index].parts = [.text(.init(text: transcript, state: .done))]
        case let .textDelta(response, item, delta, _):
            text(response, item, delta: delta)
        case let .audioTranscriptDelta(response, item, delta, _):
            text(response, "audio-" + item, delta: delta)
        case let .textDone(response, item, final, _):
            text(response, item, final: final)
        case let .audioTranscriptDone(response, item, final, _):
            text(response, "audio-" + item, final: final)
        case let .functionCallArgumentsDelta(_, _, call, delta, _):
            arguments[call, default: ""] += delta
        case let .functionCallArgumentsDone(response, _, call, name, final, _):
            let partial = arguments.removeValue(forKey: call)
            guard calls[call] == nil else { return nil }
            let index = row(id: "assistant-" + response, role: .assistant)
            let tool = AIToolCall(id: call, name: name, arguments: final.isEmpty ? (partial ?? "") : final, dynamic: true)
            calls[call] = (index, name)
            rows[index].parts.append(.toolCall(tool))
            return tool
        default: break
        }
        return nil
    }

    /// Records a dynamic result once and returns the corresponding wire-independent command.
    public mutating func addToolOutput(callID: String, output: JSONValue) throws -> AIRealtimeClientEvent? {
        guard let (index, name) = calls[callID] else { return nil }
        let json = try decisionJSONText(output)
        calls.removeValue(forKey: callID)
        rows[index].parts.append(.toolResult(.init(toolCallID: callID, toolName: name, result: output, dynamic: true)))
        return .conversationItemCreate(.functionCallOutput(callID: callID, name: name, output: json))
    }
}
