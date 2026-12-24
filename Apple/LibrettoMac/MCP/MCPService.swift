import Foundation
import MCP

/// Libretto's tools behind the MCP SDK, which speaks the protocol and checks each request.
struct MCPService: Sendable {
    static let path = "/mcp"

    private let server: Server
    private let transport: StatelessHTTPServerTransport

    init(
        port: UInt16, token: @escaping @Sendable () async -> String,
        call: @escaping @Sendable (CallTool.Parameters) async -> CallTool.Result
    ) async throws {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        server = Server(
            info: Implementation(name: "Libretto", version: version, title: "Libretto"),
            instructions: MCPTools.instructions, capabilities: .init(tools: .init()),
            // Each holds on to one of the listener's connections.
            configuration: .init(maximumSubscriptionStreams: 8)
        )
        transport = StatelessHTTPServerTransport(validators: [
            OriginValidator.localhost(port: Int(port)), TokenValidator(token: token),
            AcceptHeaderValidator(mode: .requiresJSON), ContentTypeValidator(), ProtocolVersionValidator(),
        ])
        await server.setHandler(for: ListTools.self) { _, _ in ListTools.Result(tools: MCPTools.all) }
        await server.setHandler(for: CallTool.self) { parameters, _ in await call(parameters) }
        try await server.start(transport: transport)
    }

    func respond(to request: MCPHTTPRequest) async -> HTTPResponse {
        guard request.path == Self.path else { return .error(statusCode: 404, .invalidRequest("Not Found")) }
        return await transport.handleRequest(HTTPRequest(
            method: request.method, headerFields: request.headers.map { ($0.name, $0.value) },
            body: request.body, path: request.path
        ))
    }

    func stop() async { await server.stop() }
}

/// The SDK's own check is for OAuth, which needs a sign-in server.
private struct TokenValidator: HTTPRequestValidator {
    let token: @Sendable () async -> String

    func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
        let parts = (request.value(forHeader: HTTPHeaderName.authorization) ?? "").split(separator: " ", maxSplits: 1)
        let given = parts.count == 2 && parts[0].lowercased() == "bearer" ? Array(parts[1].utf8) : []
        let wanted = Array(await token().utf8)
        // Compared in constant time, so how long it takes says nothing about the token.
        let isMatch = !wanted.isEmpty && given.count == wanted.count
            && zip(given, wanted).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
        guard !isMatch else { return nil }
        return .error(
            statusCode: 401, .invalidRequest("Missing or invalid bearer token"),
            headers: [HTTPHeaderName.wwwAuthenticate: "Bearer"]
        )
    }
}
