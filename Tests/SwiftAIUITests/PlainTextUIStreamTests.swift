import SwiftAIProvider
import SwiftAIUI
import Testing

// ai 7.1.5, transform-text-to-ui-message-stream.test.ts. Swift uses native
// stream start and finish events for the single step.
@Test(arguments: [["Hello", " ", "World"], [], ["Complete message"]])
func plainTextUIStreamPreservesEveryReleasedChunkAndBoundary(_ chunks: [String]) async throws {
    let input = AsyncThrowingStream<String, Error> { continuation in
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish()
    }
    let stream = transformTextToUIMessageStream(input)
    var parts: [LanguageStreamPart] = []
    for try await part in stream { parts.append(part) }
    let expected: [LanguageStreamPart] = [.streamStart(warnings: []), .textStart(id: "text-1")]
        + chunks.map { .textDeltaPart(id: "text-1", delta: $0) }
        + [.textEnd(id: "text-1"), .finishMetadata(reason: nil, usage: nil)]
    #expect(parts == expected)
    var reducer = AIUIMessageStreamReducer()
    let message = try reducer.consume(contentsOf: parts)
    let text = message.parts.compactMap { part in
        if case .text(let value) = part { return value.text }
        return nil
    }
    #expect(text.joined() == chunks.joined())
}
