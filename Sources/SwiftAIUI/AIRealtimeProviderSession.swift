import SwiftAIProvider

/// Native provider adapters own capture, playback and session setup. The SDK
/// never opens an additional WebSocket or asks for a client secret on this path.
public protocol AIRealtimeProviderTransport: Sendable {
    associatedtype Media: Sendable
    func connect(api: String, configuration: AIRealtimeSessionConfiguration, stream: Media?, capture: Bool,
                 signal: AIAbortSignal, receive: @escaping @Sendable (AIRealtimeMediaEvent) async -> Void) async throws
    func send(_ event: AIRealtimeClientEvent) async throws
    func startCapture(_ stream: Media?) async throws
    func stopCapture() async
    func resumePlayback() async throws
    func stopPlayback() async
    func close() async throws
    /// Must release local resources synchronously, even after setup or close timed out.
    func dispose()
}

public enum AIRealtimeMediaEvent: Sendable {
    case server(AIRealtimeServerEvent)
    case capturing(Bool)
    case playing(Bool)
}

/// Single-use owner of a provider transport. Late callbacks are ignored once
/// shutdown begins. Each phase has its own deadline, including noncooperative IO.
public actor AIRealtimeProviderSession<Transport: AIRealtimeProviderTransport> {
    public enum Status: Sendable { case idle, connecting, connected, closing, disconnected, error }
    public enum Failure: Error, Equatable { case unsupportedConnection, startupTimedOut, cleanupTimedOut, closed }
    public private(set) var status: Status = .idle
    public private(set) var isCapturing = false
    public private(set) var isPlaying = false
    public private(set) var transcript = AIRealtimeEventReducer()
    private let transport: Transport
    private let controller = AIAbortController()
    private let onError: @Sendable (Error) -> Void
    private let onToolCall: (@Sendable (AIToolCall) async throws -> JSONValue)?
    private var operation: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var setup: CheckedContinuation<Void, Error>?
    private var cleanup: [CheckedContinuation<Void, Never>] = []
    private var disposed = false

    public init(capabilities: AIRealtimeModelCapabilities, connection: AIRealtimeConnectionKind = .provider,
                onError: @escaping @Sendable (Error) -> Void = { _ in },
                onToolCall: (@Sendable (AIToolCall) async throws -> JSONValue)? = nil,
                makeTransport: () throws -> Transport) throws {
        guard connection == .provider, capabilities.connections?.contains(.provider) == true else {
            throw Failure.unsupportedConnection
        }
        self.transport = try makeTransport()
        self.onError = onError
        self.onToolCall = onToolCall
    }

    deinit {
        timeout?.cancel()
        operation?.cancel()
        controller.abort()
        if !disposed { transport.dispose() }
    }

    public func connect(api: String, configuration: AIRealtimeSessionConfiguration = .init(),
                        stream: Transport.Media? = nil, capture: Bool = true,
                        timeoutMilliseconds: UInt64 = 15_000) async throws {
        guard status == .idle else { throw Failure.closed }
        try Task.checkCancellation()
        status = .connecting
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                setup = waiter
                schedule(timeoutMilliseconds, failure: .startupTimedOut)
                operation = Task { [weak self, transport, controller] in
                    do {
                        try await transport.connect(api: api, configuration: configuration,
                            stream: stream, capture: capture, signal: controller.signal) { [weak self] event in
                            await self?.receive(event)
                        }
                        await self?.didConnect()
                    } catch { await self?.complete(.connecting, error: error) }
                }
            }
        } onCancel: { Task { await self.disconnect() } }
    }

    private func didConnect() {
        guard status == .connecting else { return }
        status = .connected
        timeout?.cancel()
        operation = nil
        setup?.resume()
        setup = nil
    }

    private func schedule(_ milliseconds: UInt64, failure: Failure) {
        timeout?.cancel()
        let phase = status
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: min(milliseconds, UInt64.max / 1_000_000) * 1_000_000) }
            catch { return }
            await self?.complete(phase, error: failure)
        }
    }

    private func receive(_ event: AIRealtimeMediaEvent) async {
        guard status == .connecting || status == .connected else { return }
        switch event {
        case .capturing(let flag): isCapturing = flag
        case .playing(let flag): isPlaying = flag
        case .server(let event):
            guard let call = transcript.receive(event), let onToolCall else { return }
            do {
                let result = try await onToolCall(call)
                guard status == .connected || status == .connecting,
                      let command = try transcript.addToolOutput(callID: call.id, output: result) else { return }
                try await transport.send(command)
            } catch { if !disposed { onError(error) } }
        }
    }

    public func send(_ event: AIRealtimeClientEvent) async throws {
        guard status == .connected else { throw Failure.closed }
        do { try await transport.send(event) }
        catch { if !disposed { onError(error) }; throw error }
    }

    public func startCapture(_ stream: Transport.Media? = nil) async throws {
        guard status == .connected else { throw Failure.closed }
        try await transport.startCapture(stream)
    }
    public func stopCapture() async { if status == .connected { await transport.stopCapture() } }
    public func resumePlayback() async throws {
        guard status == .connected else { throw Failure.closed }
        try await transport.resumePlayback()
    }
    public func stopPlayback() async { if status == .connected { await transport.stopPlayback() } }
    public func disconnect() { complete(status, error: nil) }

    public func close(timeoutMilliseconds: UInt64 = 15_000) async {
        guard !disposed else { return }
        if status == .idle { disconnect(); return }
        await withCheckedContinuation { waiter in
            cleanup.append(waiter)
            guard status != .closing else { return }
            status = .closing
            operation?.cancel()
            setup?.resume(throwing: CancellationError())
            setup = nil
            schedule(timeoutMilliseconds, failure: .cleanupTimedOut)
            operation = Task { [weak self, transport] in
                do {
                    try await transport.close()
                    await self?.complete(.closing, error: nil)
                } catch { await self?.complete(.closing, error: error) }
            }
        }
    }

    private func complete(_ phase: Status, error: Error?) {
        guard status == phase, !disposed else { return }
        disposed = true
        timeout?.cancel()
        operation?.cancel()
        controller.abort()
        transport.dispose()
        isCapturing = false
        isPlaying = false
        status = error != nil && (phase == .connecting || error as? Failure == .cleanupTimedOut) ? .error : .disconnected
        if let error { onError(error) }
        setup?.resume(throwing: error ?? CancellationError())
        setup = nil
        for waiter in cleanup { waiter.resume() }
        cleanup.removeAll()
    }
}
