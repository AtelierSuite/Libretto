import Foundation
import MCP
import Network
import os

/// Takes HTTP requests from this Mac alone, one per connection.
final class MCPHTTPListener: Sendable {
    typealias Handler = @Sendable (MCPHTTPRequest) async -> HTTPResponse

    private struct Client {
        let connection: NWConnection
        var work: Task<Void, Never>?
    }

    private struct State {
        var start: CheckedContinuation<Void, any Error>?
        var stops: [CheckedContinuation<Void, Never>] = []
        var isStopped = false
        var isClosed = false
        var clients: [ObjectIdentifier: Client] = [:]
    }

    static let connectionLimit = 32

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.tsubuzaki.Libretto.mcp", qos: .userInitiated)
    private let handler: Handler
    private let onFailure: @Sendable (any Error) -> Void
    /// How long a request may take to arrive, and each part of a response to be taken.
    private let patience: Duration
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        port: UInt16, patience: Duration = .seconds(30),
        onFailure: @escaping @Sendable (any Error) -> Void, handler: @escaping Handler
    ) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // `NWListener(using:on:)` fails with EINVAL alongside a required local endpoint, so the port goes in here.
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        listener = try NWListener(using: parameters)
        self.patience = patience
        self.handler = handler
        self.onFailure = onFailure
    }

    /// Returns once connections are being taken, or throws, such as when another app has the port.
    func start() async throws {
        listener.stateUpdateHandler = { [weak self] in self?.follow($0) }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            accept(connection)
        }
        try await withCheckedThrowingContinuation { continuation in
            state.withLock { $0.start = continuation }
            listener.start(queue: queue)
        }
    }

    /// Returns once the port is free again, with every request under way given up.
    func stop() async {
        close()
        await withCheckedContinuation { continuation in
            let isClosed = state.withLock { state in
                if !state.isClosed { state.stops.append(continuation) }
                return state.isClosed
            }
            if isClosed { continuation.resume() }
        }
    }

    private func close() {
        let clients = state.withLock { state in
            state.isStopped = true
            defer { state.clients = [:] }
            return Array(state.clients.values)
        }
        listener.cancel()
        for client in clients {
            client.work?.cancel()
            client.connection.cancel()
        }
    }

    private func follow(_ change: NWListener.State) {
        let result: Result<Void, any Error>
        switch change {
        case .ready: result = .success(())
        case .waiting(let error), .failed(let error): result = .failure(error)
        case .cancelled:
            result = .failure(CancellationError())
            let stops = state.withLock { state in
                defer { state.stops = [] }
                state.isClosed = true
                return state.stops
            }
            stops.forEach { $0.resume() }
        default: return
        }
        let (start, wasStopped) = state.withLock { state in
            defer { state.start = nil }
            return (state.start, state.isStopped)
        }
        // Closing marks it stopped, so the cancellation that follows isn't taken for a failure of its own.
        if case .failure = result, !wasStopped { close() }
        if let start {
            start.resume(with: result)
        } else if case .failure(let error) = result, !wasStopped {
            onFailure(error)
        }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let isAccepted = state.withLock { state in
            guard !state.isStopped, state.clients.count < Self.connectionLimit else { return false }
            state.clients[id] = Client(connection: connection)
            return true
        }
        guard isAccepted else { return connection.cancel() }
        connection.stateUpdateHandler = { [weak self] change in
            switch change {
            case .failed: connection.cancel()
            case .cancelled:
                self?.state.withLock { $0.clients.removeValue(forKey: id) }?.work?.cancel()
                connection.stateUpdateHandler = nil
            default: break
            }
        }
        connection.start(queue: queue)
        let work = Task {
            try? await serve(connection)
            connection.cancel()
        }
        let isKept = state.withLock { state in
            state.clients[id]?.work = work
            return state.clients[id] != nil
        }
        if !isKept { work.cancel() }
    }

    private func serve(_ connection: NWConnection) async throws {
        let response: HTTPResponse
        do {
            guard let request = try await limited(connection, { try await Self.request(from: connection) }) else { return }
            Self.watch(connection)
            response = await handler(request)
        } catch let refusal as MCPHTTPReader.Refusal {
            response = HTTPResponse(statusCode: refusal.status)
        }
        try Task.checkCancellation()
        let head = Self.head(of: response) + (response.bodyData ?? Data())
        try await limited(connection) { try await Self.send(head, over: connection) }
        guard case .stream(let events) = response.body else { return }
        for try await event in events {
            try await limited(connection) { try await Self.send(event, over: connection) }
        }
    }

    /// Cancels the connection, and so whatever waits on it, if `body` takes too long.
    private func limited<T: Sendable>(_ connection: NWConnection, _ body: () async throws -> T) async throws -> T {
        let deadline = Task { [patience] in
            guard (try? await Task.sleep(for: patience)) != nil else { return }
            connection.cancel()
        }
        defer { deadline.cancel() }
        return try await body()
    }

    /// The request, or nothing if the connection ends before it's whole.
    private static func request(from connection: NWConnection) async throws -> MCPHTTPRequest? {
        var reader = MCPHTTPReader()
        while let data = try await receive(from: connection) {
            if let request = try reader.append(data) { return request }
        }
        return nil
    }

    /// Gives up on a client that leaves before it has its answer.
    private static func watch(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if isComplete || error != nil || data == nil { connection.cancel() } else { watch(connection) }
        }
    }

    private static func receive(from connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, _, error in
                if let data, !data.isEmpty { return continuation.resume(returning: data) }
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: nil) }
            }
        }
    }

    private static func send(_ data: Data, over connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private static func head(of response: HTTPResponse) -> Data {
        // The system's own wording can be in the person's language, which a status line can't hold.
        let reason = HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
        var lines = ["HTTP/1.1 \(response.statusCode) \(reason.allSatisfy(\.isASCII) ? reason : "Status")"]
        for (name, value) in response.headers.sorted(by: { $0.key < $1.key })
        where !["connection", "content-length"].contains(name.lowercased()) { lines.append("\(name): \(value)") }
        // A stream has no length: it ends when the connection does.
        if case .stream = response.body {} else { lines.append("Content-Length: \(response.bodyData?.count ?? 0)") }
        return Data((lines + ["Connection: close", "", ""]).joined(separator: "\r\n").utf8)
    }
}
