import Foundation

enum MCPPath {
    /// The place an agent's path names: a full one, or one from the person's own home folder.
    static func location(_ path: String) -> URL? {
        guard path == "~" || path.hasPrefix("~/") else { return path.hasPrefix("/") ? URL(filePath: path) : nil }
        // In the sandbox, `NSHomeDirectory()` is the app's container.
        let home = getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) } ?? NSHomeDirectory()
        return URL(filePath: home + path.dropFirst())
    }

    /// What is there, once every symlink and `..` is followed, or nil when nothing is.
    static func resolve(_ url: URL) -> URL? {
        guard let resolved = realpath(url.path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved))
    }

    /// Whether two places are one file, through a link or in other letter case too.
    static func isSame(_ first: URL, _ second: URL) -> Bool {
        var (one, other) = (stat(), stat())
        if stat(first.path, &one) == 0, stat(second.path, &other) == 0 {
            return one.st_dev == other.st_dev && one.st_ino == other.st_ino
        }
        return first.standardizedFileURL.resolvingSymlinksInPath().path
            == second.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// What a path leads to in a folder, or nil when nothing is there, it lies outside or it is hidden.
    static func item(at url: URL, in folder: URL) -> URL? {
        guard let root = resolve(folder), let item = resolve(url),
              item.pathComponents.starts(with: root.pathComponents) else { return nil }
        var place = item
        while place.pathComponents.count > root.pathComponents.count {
            guard (try? place.resourceValues(forKeys: [.isHiddenKey]))?.isHidden != true else { return nil }
            place.deleteLastPathComponent()
        }
        return item
    }
}
