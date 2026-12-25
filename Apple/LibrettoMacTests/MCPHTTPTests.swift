import Foundation
import MCP
import Network
import os
import Testing
@testable import LibrettoMac

@Suite("MCP over HTTP", .serialized)
struct MCPHTTPTests {
    private static let start = "POST /mcp?a=b HTTP/1.1\r\nHost: 127.0.0.1\r\n"

    /// The request, or the status it is refused with, or that more is waited for.
    private func read(_ text: String, by size: Int = .max) -> String {
        var reader = MCPHTTPReader()
        var rest = Data(text.utf8)[...]
        do {
            while !rest.isEmpty {
                let piece = rest.prefix(size)
                rest = rest.dropFirst(size)
                if let request = try reader.append(Data(piece)) {
                    return request.path + " " + String(decoding: request.body, as: UTF8.self)
                }
            }
            return "incomplete"
        } catch {
            return "\((error as? MCPHTTPReader.Refusal)?.status ?? 0)"
        }
    }

    @Test("Requests are read however they arrive", arguments: [1, 2, 7, .max])
    func reading(size: Int) {
        let chunked = Self.start + "Transfer-Encoding: chunked\r\n\r\n"
        #expect(read(Self.start + "Content-Length: 4\r\n\r\nbody", by: size) == "/mcp body")
        #expect(read(Self.start + "\r\n", by: size) == "/mcp ")
        #expect(read(chunked + "3;a=b\r\nbod\r\n1\r\ny\r\n0\r\n\r\n", by: size) == "/mcp body")
        #expect(read(chunked + "4\r\nbody\r\n0\r\nA: b\r\n\r\n", by: size) == "/mcp body")
        for part in [
            Self.start, Self.start + "Content-Length: 5\r\n\r\nbody", chunked + "4\r\nbody\r\n", chunked + "4\r\nbody\r\n0\r\n",
            chunked + "4\r\nbody\r\n0\r\n\r", chunked + "4\r\nbody\r\n0\r\nA: b\r\n",
        ] { #expect(read(part, by: size) == "incomplete", "\(part)") }
    }

    @Test("Ambiguous, broken and oversized requests are refused")
    func refusing() {
        let chunked = Self.start + "Transfer-Encoding: chunked\r\n\r\n"
        let long = String(repeating: "a", count: MCPHTTPReader.headerLimit)
        let refusals: [(String, String)] = [
            ("POST /mcp HTTP/1.1\r\n\r\n", "400"), ("POST /mcp HTTP/1.0\r\n\r\n", "/mcp "), ("nonsense\r\n\r\n", "400"),
            (Self.start + "Host: 127.0.0.1\r\n\r\n", "400"),
            (Self.start + "Origin: a\r\nOrigin: b\r\n\r\n", "400"),
            (Self.start + "Authorization: a\r\nauthorization: a\r\n\r\n", "400"),
            (Self.start + "Content-Length: 0\r\nContent-Length: 0\r\n\r\n", "400"),
            (Self.start + "Accept: a\r\nAccept: b\r\n\r\n", "/mcp "),
            (Self.start + "Accept : a\r\n\r\n", "400"), (Self.start + "Accept: a\nHost: b\r\n\r\n", "400"),
            (Self.start + "Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n", "400"),
            (Self.start + "Transfer-Encoding: gzip\r\n\r\n", "501"),
            (Self.start + "Content-Length: -1\r\n\r\n", "400"), (Self.start + "Content-Length: +1\r\n\r\n", "400"),
            (Self.start + "Content-Length: 99999999999\r\n\r\n", "413"),
            (Self.start + "Content-Length: 99999999999999999999999\r\n\r\n", "413"),
            (chunked + "7fffffffffffffff\r\n", "413"), (chunked + "ffffffffffffffffff\r\n", "413"),
            (chunked + "zz\r\n", "400"), (chunked + "-1\r\n", "400"), (chunked + "\r\n", "400"),
            (chunked + "1\r\nabc\r\n", "400"), (chunked + "1;" + long.prefix(2000), "400"),
            (Self.start + "A: " + long, "431"),
        ]
        for (request, answer) in refusals { #expect(read(request) == answer, "\(request.prefix(200))") }
    }

    @Test("A large body in small pieces is read in good time", .timeLimit(.minutes(1)))
    func largeBody() {
        let body = String(repeating: "a", count: 8 * 1024 * 1024)
        #expect(read(Self.start + "Content-Length: \(body.count)\r\n\r\n" + body, by: 4096).count == body.count + 5)
    }

    @Test("Chunks are not all framing")
    func rawLimit() throws {
        var reader = MCPHTTPReader()
        _ = try reader.append(Data((Self.start + "Transfer-Encoding: chunked\r\n\r\n").utf8))
        let chunks = Data(String(repeating: "1;" + String(repeating: "x", count: 1000) + "\r\na\r\n", count: 1000).utf8)
        #expect(throws: MCPHTTPReader.Refusal(status: 413)) {
            for _ in 0..<40 { _ = try reader.append(chunks) }
        }
    }

    // MARK: - Listening

    private func withListener(
        patience: Duration = .seconds(30), handler: @escaping MCPHTTPListener.Handler,
        _ body: (MCPHTTPListener, UInt16) async throws -> Void
    ) async throws {
        let port = UInt16.random(in: 20_000...45_000)
        let listener = try MCPHTTPListener(port: port, patience: patience, onFailure: { _ in }, handler: handler)
        try await listener.start()
        do { try await body(listener, port) } catch {
            await listener.stop()
            throw error
        }
        await listener.stop()
    }

    private func connect(_ port: UInt16, sending text: String) -> NWConnection {
        let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.start(queue: .global())
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
        return connection
    }

    /// Everything sent back until the connection ends.
    private func answer(from connection: NWConnection) async -> String {
        var received = Data()
        while true {
            let (data, isDone) = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    continuation.resume(returning: (data, isComplete || error != nil))
                }
            }
            received.append(data ?? Data())
            if isDone { return String(decoding: received, as: UTF8.self) }
        }
    }

    @Test("Streams are sent as they come, and end with the connection")
    func streaming() async throws {
        try await withListener(handler: { _ in
            .stream(AsyncThrowingStream { continuation in
                for part in ["data: 1\n\n", "data: 2\n\n"] { continuation.yield(Data(part.utf8)) }
                continuation.finish()
            }, headers: ["Content-Type": "text/event-stream"])
        }) { _, port in
            let answer = await answer(from: connect(port, sending: Self.start + "\r\n"))
            #expect(answer.hasPrefix("HTTP/1.1 200 "))
            #expect(!answer.contains("Content-Length"))
            #expect(answer.hasSuffix("\r\n\r\ndata: 1\n\ndata: 2\n\n"))
        }
    }

    @Test("A request that never arrives whole is given up on", .timeLimit(.minutes(1)))
    func idling() async throws {
        try await withListener(patience: .milliseconds(300), handler: { _ in .ok() }) { _, port in
            #expect(await answer(from: connect(port, sending: "POST /mcp HTT")) == "")
        }
    }

    @Test("Only so many clients are taken at once", .timeLimit(.minutes(1)))
    func limit() async throws {
        try await withListener(handler: { _ in .ok() }) { _, port in
            let waiting = (0..<MCPHTTPListener.connectionLimit).map { _ in connect(port, sending: "POST") }
            try await Task.sleep(for: .milliseconds(300))
            #expect(await answer(from: connect(port, sending: Self.start + "\r\n")) == "")
            waiting.forEach { $0.cancel() }
            try await Task.sleep(for: .milliseconds(300))
            #expect(await answer(from: connect(port, sending: Self.start + "\r\n")).hasPrefix("HTTP/1.1 200 "))
        }
    }

    @Test("Work stops when its client leaves, and when the server does", .timeLimit(.minutes(1)), arguments: [true, false])
    func abandoning(clientLeaves: Bool) async throws {
        let (events, report) = AsyncStream.makeStream(of: String.self)
        try await withListener(handler: { _ in
            report.yield("started")
            try? await Task.sleep(for: .seconds(50))
            report.yield(Task.isCancelled ? "cancelled" : "finished")
            return .ok()
        }) { listener, port in
            let connection = connect(port, sending: Self.start + "\r\n")
            var event = events.makeAsyncIterator()
            #expect(await event.next() == "started")
            if clientLeaves { connection.cancel() } else { await listener.stop() }
            #expect(await event.next() == "cancelled")
        }
    }
}
