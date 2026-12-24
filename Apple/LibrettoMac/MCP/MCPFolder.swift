import Foundation

/// A folder assistants may open documents from, kept across launches.
struct MCPFolder: Codable, Identifiable, Hashable, Sendable {
    let path: String
    let bookmark: Data

    var id: String { path }

    init?(_ url: URL) {
        guard let bookmark = try? url.bookmarkData(options: .withSecurityScope) else { return nil }
        path = Self.path(of: url)
        self.bookmark = bookmark
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        path = Self.path(of: URL(filePath: try values.decode(String.self, forKey: .path)))
        bookmark = try values.decode(Data.self, forKey: .bookmark)
    }

    /// One spelling for each folder: open panels end a path with a slash, and bookmarks don't.
    private static func path(of url: URL) -> String { (MCPPath.resolve(url) ?? url.standardizedFileURL).path }

    /// The folder where it is now, with its bookmark renewed if it has gone
    /// stale. One that can't be reached, as on a disk not connected, stays as it was.
    var renewed: MCPFolder {
        guard let (url, isStale) = resolved else { return self }
        let access = ScopedAccess(url)
        return withExtendedLifetime(access) {
            isStale || Self.path(of: url) != path ? MCPFolder(url) ?? self : self
        }
    }

    var url: URL? { resolved?.url }

    private var resolved: (url: URL, isStale: Bool)? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil, bookmarkDataIsStale: &isStale
        ) else { return nil }
        return (url, isStale)
    }
}

/// Access to somewhere outside the sandbox, for as long as this is kept.
final class ScopedAccess: Sendable {
    private let url: URL

    /// Nil when there is no access to be had, or none is needed.
    init?(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else { return nil }
        self.url = url
    }

    deinit { url.stopAccessingSecurityScopedResource() }
}
