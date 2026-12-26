import Foundation
import SwiftAIUI
import SwiftAIProvider
import Testing

private enum MediaError: Error { case failure }
private final class MediaLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ value: String) { lock.withLock { entries.append(value) } }
    var values: [String] { lock.withLock { entries } }
}

private actor MediaFixture: AIRealtimeProviderTransport {
    let log = MediaLog()
    let started = AIAbortController(), closing = AIAbortController()
    let startup: AIAbortController?, cleanup: AIAbortController?
    let fail: Bool
    private(set) var signal: AIAbortSignal?
    private(set) var sent: [AIRealtimeClientEvent] = []
    private var callback: (@Sendable (AIRealtimeMediaEvent) async -> Void)?
    init(startup: AIAbortController? = nil, cleanup: AIAbortController? = nil, fail: Bool = false) {
        self.startup = startup
        self.cleanup = cleanup
        self.fail = fail
    }
    func connect(api: String, configuration: AIRealtimeSessionConfiguration, stream: String?, capture: Bool,
                 signal: AIAbortSignal, receive: @escaping @Sendable (AIRealtimeMediaEvent) async -> Void) async throws {
        self.signal = signal
        callback = receive
        log.add([api, configuration.instructions ?? "", stream ?? ""].joined(separator: "|"))
        started.abort()
        if let startup { _ = await startup.signal.waitUntilAborted() }
        await receive(.server(.sessionCreated(sessionID: "session", raw: [:])))
        await receive(.capturing(capture))
    }
    func emit(_ event: AIRealtimeServerEvent) async { await callback?(.server(event)) }
    func send(_ event: AIRealtimeClientEvent) async throws {
        if fail { throw MediaError.failure }
        sent.append(event)
    }
    func startCapture(_ stream: String?) async throws { log.add(stream ?? ""); await callback?(.capturing(true)) }
    func stopCapture() async { await callback?(.capturing(false)) }
    func resumePlayback() async throws { await callback?(.playing(true)) }
    func stopPlayback() async { await callback?(.playing(false)) }
    func close() async throws {
        log.add("close")
        closing.abort()
        if let cleanup { _ = await cleanup.signal.waitUntilAborted() }
        if fail { throw MediaError.failure }
    }
    nonisolated func dispose() { log.add("dispose") }
}

@Suite(.timeLimit(.minutes(1))) struct RealtimeProviderTransportReleaseTests {
    private typealias Session = AIRealtimeProviderSession<MediaFixture>
    private let capabilities = AIRealtimeModelCapabilities(conversation: .turnBased, transports: [.webRTC], connections: [.provider])
    private func session(_ transport: MediaFixture) throws -> Session {
        try Session(capabilities: capabilities, onError: { _ in transport.log.add("error") },
                    onToolCall: { _ in ["temperature": 21] }, makeTransport: { transport })
    }
    @Test func mediaAndToolOutput() async throws {
        let fixture = MediaFixture()
        let owner = try session(fixture)
        try await owner.connect(api: "/provider-session", configuration: .init(instructions: "Be concise"), stream: "mic", capture: false)
        #expect(fixture.log.values == ["/provider-session|Be concise|mic"])
        #expect(await owner.status == .connected)
        #expect(await !owner.isCapturing)
        await fixture.emit(.inputTranscriptionCompleted(itemID: "user", transcript: "Hello", raw: [:]))
        #expect(await owner.transcript.messages.first?.role == .user)
        try await owner.startCapture("stream")
        #expect(await owner.isCapturing)
        await owner.stopCapture()
        #expect(await !owner.isCapturing)
        try await owner.resumePlayback()
        #expect(await owner.isPlaying)
        await owner.stopPlayback()
        #expect(await !owner.isPlaying)
        await fixture.emit(.functionCallArgumentsDelta(responseID: "r", itemID: "i", callID: "c", delta: "", raw: [:]))
        await fixture.emit(.functionCallArgumentsDone(responseID: "r", itemID: "i", callID: "c", name: "weather", arguments: "{}", raw: [:]))
        #expect(await fixture.sent == [.conversationItemCreate(.functionCallOutput(callID: "c", name: "weather", output: #"{"temperature":21}"#))])
        await owner.close()
    }

    @Test func concurrentClose() async throws {
        let cleanup = AIAbortController()
        let fixture = MediaFixture(cleanup: cleanup)
        let owner = try session(fixture)
        try await owner.connect(api: "/api")
        let first = Task { await owner.close() }
        _ = await fixture.closing.signal.waitUntilAborted()
        let second = Task { await owner.close() }
        #expect(await owner.status == .closing)
        #expect(fixture.log.values == ["/api||", "close"])
        cleanup.abort()
        await first.value
        await second.value
        #expect(fixture.log.values == ["/api||", "close", "dispose"])
        #expect(await owner.status == .disconnected)
        #expect(await fixture.signal?.isAborted == true)
    }

    @Test func commandsAndCleanupReportFailures() async throws {
        let fixture = MediaFixture(fail: true)
        let owner = try session(fixture)
        try await owner.connect(api: "/api")
        await #expect(throws: MediaError.failure) { try await owner.send(.sessionUpdate(.init())) }
        #expect(fixture.log.values == ["/api||", "error"])
        #expect(await owner.status == .connected)
        await owner.close()
        #expect(fixture.log.values == ["/api||", "error", "close", "dispose", "error"])
        #expect(await owner.status == .disconnected)
    }

    @Test(arguments: ["disconnect", "startup", "cleanup"])
    func lateCallbacksAndDeadlines(_ action: String) async throws {
        let startup = AIAbortController(), cleanup = AIAbortController()
        let fixture = MediaFixture(startup: startup, cleanup: cleanup)
        let owner = try session(fixture)
        let start = Task { try await owner.connect(api: "/api", timeoutMilliseconds: action == "startup" ? 5 : 100) }
        _ = await fixture.started.signal.waitUntilAborted()
        if action == "disconnect" { await owner.disconnect() }
        if action == "cleanup" {
            let close = Task { await owner.close(timeoutMilliseconds: 160) }
            _ = await fixture.closing.signal.waitUntilAborted()
            try await Task.sleep(nanoseconds: 110_000_000)
            #expect(await owner.status == .closing)
            #expect(!fixture.log.values.contains("error"))
            await close.value
        }
        if action == "startup" {
            await #expect(throws: Session.Failure.startupTimedOut) { try await start.value }
        } else { await #expect(throws: CancellationError.self) { try await start.value } }
        startup.abort()
        cleanup.abort()
        await fixture.emit(.sessionCreated(sessionID: "late", raw: [:]))
        #expect(await owner.transcript.events.isEmpty)
        #expect(await fixture.signal?.isAborted == true)
        #expect(await !owner.isCapturing)
        #expect(await owner.status == (action == "disconnect" ? .disconnected : .error))
        #expect(fixture.log.values.filter { $0 == "dispose" }.count == 1)
        #expect(fixture.log.values.filter { $0 == "error" }.count == (action == "disconnect" ? 0 : 1))
    }

    @Test func unsupportedSetup() {
        #expect(throws: Session.Failure.unsupportedConnection) {
            _ = try Session(capabilities: capabilities, connection: .clientSecretWebSocket) {
                Issue.record("Unexpected provider construction")
                return MediaFixture()
            }
        }
    }
}
