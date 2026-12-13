import Foundation
import SwiftAIProvider

/// Wraps a plain text sequence in the native UI stream's single text part.
public func transformTextToUIMessageStream(
    _ stream: AsyncThrowingStream<String, Error>,
    textID: String = "text-1"
) -> AsyncThrowingStream<LanguageStreamPart, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            continuation.yield(.streamStart(warnings: []))
            continuation.yield(.textStart(id: textID))
            do {
                for try await delta in stream {
                    try Task.checkCancellation()
                    continuation.yield(.textDeltaPart(id: textID, delta: delta))
                }
                try Task.checkCancellation()
                continuation.yield(.textEnd(id: textID))
                continuation.yield(.finishMetadata(reason: nil, usage: nil))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}
