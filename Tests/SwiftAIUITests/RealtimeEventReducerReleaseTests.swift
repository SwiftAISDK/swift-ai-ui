import SwiftAIProvider
import SwiftAIUI
import Testing

@Suite struct RealtimeEventReducerReleaseTests {
    @Test(arguments: [
        AIRealtimeServerEvent.sessionStarted(sessionID: "live-1", delegationMode: nil, raw: [:]),
        .sessionClosed(sessionID: nil, usage: .init(seconds: 10), reason: "closed", raw: [:]),
        .sessionUsage(usage: .init(seconds: 5), contextWindowUsageRatio: nil, raw: [:]),
        .audioChunk(delta: "audio", raw: [:]),
        .transcriptFragment(speaker: .assistant, delta: "fragment", startMilliseconds: 0, endMilliseconds: 100, raw: [:]),
        .delegationCreated(delegationID: "d", target: nil, offsetMilliseconds: nil, responseID: nil, raw: [:]),
        .commandAcknowledged(command: "session.update", clientEventID: nil, raw: [:])
    ])
    func preservesTurn(_ event: AIRealtimeServerEvent) {
        var state = AIRealtimeEventReducer()
        state.receive(.textDelta(responseID: "r", itemID: "i", delta: "Hel", raw: [:]))
        let before = state
        #expect(state.receive(event) == nil)
        #expect(state.messages == before.messages)
        #expect(state.events == before.events + [event])
        state.receive(.textDelta(responseID: "r", itemID: "i", delta: "lo", raw: [:]))
        #expect(state.messages.count == 1)
        #expect(state.messages[0].parts == [.text(.init(id: "i", text: "Hello", state: .streaming))])
        state.receive(.textDone(responseID: "r", itemID: "i", text: "Hello", raw: [:]))
        #expect(state.messages[0].role == .assistant)
        #expect(state.messages[0].parts == [.text(.init(id: "i", text: "Hello", state: .done))])
    }

    @Test func toolOutput() throws {
        var state = AIRealtimeEventReducer()
        let args = #"{"city":"Paris"}"#
        state.receive(.functionCallArgumentsDelta(responseID: "r", itemID: "i", callID: "c", delta: args, raw: [:]))
        let tool = state.receive(.functionCallArgumentsDone(responseID: "r", itemID: "i", callID: "c",
            name: "getWeather", arguments: args, raw: [:]))
        let call = try #require(tool)
        #expect(try secureJSONParse(call.arguments) == ["city": "Paris"])
        let output: JSONValue = ["temperature": 22]
        #expect(try state.addToolOutput(callID: "c", output: output) == .conversationItemCreate(
            .functionCallOutput(callID: "c", name: "getWeather", output: #"{"temperature":22}"#)))
        #expect(try state.addToolOutput(callID: "c", output: output) == nil)
        #expect(state.messages[0].parts == [.toolCall(call), .toolResult(.init(toolCallID: "c",
            toolName: "getWeather", result: output, dynamic: true))])
    }

    @Test func delayedTranscript() {
        var state = AIRealtimeEventReducer()
        state.receive(.audioCommitted(itemID: "user-item-1", previousItemID: nil, raw: [:]))
        state.receive(.textDelta(responseID: "r", itemID: "i", delta: "Yes, I can hear you.", raw: [:]))
        state.receive(.textDone(responseID: "r", itemID: "i", text: nil, raw: [:]))
        #expect(state.messages.count == 1)
        state.receive(.inputTranscriptionCompleted(itemID: "user-item-1", transcript: "Can you hear me?", raw: [:]))
        #expect(state.messages == [
            .init(id: "user-user-item-1", role: .user, parts: [.text(.init(text: "Can you hear me?", state: .done))]),
            .init(id: "assistant-r", role: .assistant, parts: [.text(.init(id: "i", text: "Yes, I can hear you.", state: .done))])
        ])
    }
}
