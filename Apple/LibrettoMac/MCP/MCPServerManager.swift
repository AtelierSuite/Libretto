import Foundation
import MCP
import Network
import Observation

/// Runs the MCP server assistants on this Mac connect to, as set in Settings.
@MainActor
@Observable
final class MCPServerManager {
    static let shared = MCPServerManager()
    static let defaultPort: UInt16 = 48128

    private static let enabledKey = "MCPServerEnabled"
    private static let readOnlyKey = "MCPServerReadOnly"
    private static let foldersKey = "MCPAuthorizedFolders"

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            update()
        }
    }

    var isReadOnly: Bool {
        didSet { defaults.set(isReadOnly, forKey: Self.readOnlyKey) }
    }

    private(set) var isRunning = false
    private(set) var lastError: String?
    private(set) var folders: [MCPFolder]

    @ObservationIgnored let port: UInt16
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keychain: MCPTokenKeychain
    @ObservationIgnored private var token = ""
    @ObservationIgnored private var service: MCPService?
    @ObservationIgnored private var listener: MCPHTTPListener?
    /// Tells one run of the server from the next, so a late failure of an old one is ignored.
    @ObservationIgnored private var run: UUID?
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var activity: NSObjectProtocol?

    init(port: UInt16 = defaultPort, defaults: UserDefaults = .standard, keychain: MCPTokenKeychain = MCPTokenKeychain()) {
        self.port = port
        self.defaults = defaults
        self.keychain = keychain
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        isReadOnly = defaults.bool(forKey: Self.readOnlyKey)
        folders = defaults.data(forKey: Self.foldersKey)
            .flatMap { try? JSONDecoder().decode([MCPFolder].self, from: $0) } ?? []
        renewFolders()
    }

    var endpoint: String { "http://127.0.0.1:\(port)\(MCPService.path)" }

    var clientConfiguration: String {
        let server: [String: Any] = ["type": "http", "url": endpoint, "headers": ["Authorization": "Bearer \(token)"]]
        let data = try? JSONSerialization.data(
            withJSONObject: ["mcpServers": ["libretto": server]],
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    // MARK: - Running

    func startIfEnabled() {
        if isEnabled { update() }
    }

    /// Starts or stops the server to match the setting, one change after
    /// another, so turning it off and on again finds the port free.
    private func update() {
        enqueue { [self] in
            if isEnabled { await start() } else { await stop() }
        }
    }

    private func enqueue(_ change: @escaping @MainActor () async -> Void) {
        let previous = transition
        transition = Task {
            await previous?.value
            await change()
        }
    }

    /// Returns once the server matches the setting.
    func settle() async { await transition?.value }

    private func start() async {
        guard run == nil else { return }
        lastError = nil
        let run = UUID()
        self.run = run
        _ = TypingMonitor.shared
        do {
            if token.isEmpty { token = try keychain.load() ?? "" }
            if token.isEmpty { try makeToken() }
            let service = try await MCPService(
                port: port, token: { [weak self] in await self?.token ?? "" },
                call: { [weak self] parameters in
                    guard let self else { return CallTool.Result(isError: true) }
                    return await MCPTools.call(parameters, on: self)
                }
            )
            self.service = service
            let listener = try MCPHTTPListener(port: port, onFailure: { [weak self] error in
                Task { @MainActor in self?.enqueue { await self?.fail(error, in: run) } }
            }, handler: { request in
                // Kept from napping while it works, as it is usually behind the assistant's own app.
                let activity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep, reason: "Answering an assistant"
                )
                defer { ProcessInfo.processInfo.endActivity(activity) }
                return await service.respond(to: request)
            })
            try await listener.start()
            self.listener = listener
            isRunning = true
            activity = ProcessInfo.processInfo.beginActivity(
                options: .automaticTerminationDisabled, reason: "Assistants can connect"
            )
        } catch {
            await fail(error, in: run)
        }
    }

    private func stop() async {
        lastError = nil
        await tearDown()
    }

    private func fail(_ error: any Error, in run: UUID) async {
        guard self.run == run else { return }
        await tearDown()
        if let error = error as? NWError, case .posix(.EADDRINUSE) = error {
            lastError = String(format: String(localized: "Settings.MCP.PortInUse"), String(port))
        } else {
            lastError = error.localizedDescription
        }
    }

    private func tearDown() async {
        isRunning = false
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        let (listener, service) = (listener, service)
        (self.listener, self.service, run) = (nil, nil, nil)
        await listener?.stop()
        await service?.stop()
    }

    // MARK: - Token

    func regenerateToken() {
        do {
            try makeToken()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func makeToken() throws {
        let new = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        try keychain.save(new)
        token = new
    }

    // MARK: - Folders

    func addFolder(_ url: URL) {
        guard let folder = MCPFolder(url) else {
            lastError = CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: url.path]).localizedDescription
            return
        }
        // Why the server isn't running still holds.
        if isRunning || !isEnabled { lastError = nil }
        setFolders(folders.filter { $0.id != folder.id } + [folder])
    }

    func removeFolder(_ folder: MCPFolder) {
        setFolders(folders.filter { $0.id != folder.id })
    }

    /// Catches up with folders renamed or moved since they were added.
    func renewFolders() {
        let renewed = folders.map(\.renewed)
        // Of two entries for one folder, the one that can be reached is kept.
        if renewed != folders { setFolders(renewed.filter { $0.url != nil } + renewed.filter { $0.url == nil }) }
    }

    private func setFolders(_ new: [MCPFolder]) {
        var seen: Set<String> = []
        folders = new.filter { seen.insert($0.id).inserted }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        defaults.set(try? JSONEncoder().encode(folders), forKey: Self.foldersKey)
    }
}
