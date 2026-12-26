import Foundation
import SwiftAI
import SwiftAIProvider
import SwiftAIUI
import Testing

@Suite struct StreamReplayReleaseTests {
    private func call(_ id: String) -> AIToolCall { .init(id: id, name: "build", arguments: "{}") }
    private func running(_ id: String) -> AIToolResult {
        .init(toolCallID: id, toolName: "build", result: "Building", providerMetadata: ["test": ["status": "running"]])
    }

    @Test(arguments: ["finish", "interrupted", "failure"])
    func continuationPreservesRunningAndLateResults(_ mode: String) throws {
        var reducer = AIUIMessageStreamReducer()
        let early = running("a")
        try reducer.consume(.toolCall(call("a")))
        try reducer.consume(.toolCall(call("a")))
        try reducer.consume(.finish(reason: "tool-calls", usage: nil))
        try reducer.consume(.toolResult(early))
        try reducer.consume(.toolResult(early))
        try reducer.consume(.textStart(id: "b"))
        try reducer.consume(.textDeltaPart(id: "b", delta: "Working"))
        try reducer.consume(.textEnd(id: "b"))
        let late = AIToolResult(toolCallID: "a", toolName: "build", result: mode == "failure" ? "Failed" : "Done", isError: mode == "failure")
        try reducer.consume(.toolResult(late))
        if mode == "finish" { try reducer.consume(.finish(reason: "stop", usage: nil)) }
        let saved = try validateUIMessages([reducer.message])
        let messages = try convertToModelMessages(saved)
        #expect(messages.map(\.role) == [.assistant, .tool, .assistant, .tool])
        #expect(messages.map(\.content) == [[.toolCall(call("a"))], [.toolResult(early)], [.text("Working")], [.toolResult(late)]])
    }

    @Test func explicitLateOrderAndFailFast() throws {
        let late = ["c", "a"].map { AIToolResult(toolCallID: $0, toolName: "build", result: .string("done-" + $0)) }
        let message = AIUIMessage.assistant(parts: [
            .toolCall(call("a")), .toolCall(call("c")), .toolResult(running("a")), .toolResult(running("c")),
            .text(.init(text: "Working")), .text(.init(text: "Resumed")), .toolResult(late[0]), .toolResult(late[1])
        ])
        let messages = try convertToModelMessages([message])
        #expect(messages.last?.content == late.map(AIContentPart.toolResult))
        for invalid in [AIToolResult(toolCallID: "", toolName: "build", result: "invalid"),
                        AIToolResult(toolCallID: "a", toolName: "build", result: .number(.infinity), providerMetadata: ["test": ["status": "running"]])] {
            let parts = [AIUIMessagePart.toolCall(call("a"))] + Array(repeating: .toolResult(invalid), count: 100)
            let status = safeValidateUIMessages([.assistant(parts: parts)])
            #expect(status.issues.count == 1)
            #expect(status.issues.first?.path.contains("parts[1]") == true)
        }
    }

    @Test func retractionFileMetadataAndCitations() throws {
        let file = AIStreamFile(mediaType: "application/pdf", data: Data([1]), filename: "original.pdf")
        let citation = AICitation(source: .init(id: "cited", sourceType: "url", url: "https://example.com/cited",
                                                  title: "Cited reference"), startIndex: 0, endIndex: 5)
        var reducer = AIUIMessageStreamReducer()
        try reducer.consume(.file(file))
        try reducer.consume(.finish(reason: "tool-calls", usage: nil))
        try reducer.consume(.textStart(id: "t"))
        try reducer.consume(.textDeltaPart(id: "t", delta: "retracted"))
        try reducer.consume(.resetStep)
        try reducer.consume(.textStart(id: "t"))
        try reducer.consume(.textDeltaPart(id: "t", delta: "Hello"))
        try reducer.consume(.textEndWithCitations(id: "t", citations: [citation]))
        try reducer.consume(.toolCall(call("a")))
        let saved = try validateUIMessages([reducer.message])
        #expect(saved.first?.parts.first == .file(file))
        #expect(saved.first?.parts.contains(.text(.init(id: "t", text: "Hello", state: .done, citations: [citation]))) == true)
        #expect(saved.first?.parts.last == .toolCall(call("a")))
        #expect(!call("a").providerExecuted)
        #expect(call("a").providerMetadata.isEmpty)
        #expect(!String(describing: saved).contains("retracted"))
    }
}
