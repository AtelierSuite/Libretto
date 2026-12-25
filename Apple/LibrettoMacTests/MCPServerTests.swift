import AppKit
import MCP
import Testing
@testable import LibrettoEngine
@testable import LibrettoMac

/// Drives the server as a client does, over HTTP.
@MainActor
@Suite("MCP server", .serialized)
struct MCPServerTests {
    private struct Reply {
        var isError: Bool
        var texts: [String]
        var images: [Data]

        var object: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data((texts.first ?? "").utf8))) as? [String: Any] ?? [:]
        }
    }

    private let report = "# Report\n\nOpening words.\n\n## Budget\n\nSpend less on taxis.\n\n## Schedule\n\nStart in May."

    /// Runs a server with settings and a keychain item of its own.
    private func withServer(_ body: (MCPServerManager, URL) async throws -> Void) async throws {
        let id = "LibrettoTests-" + UUID().uuidString
        let folder = FileManager.default.temporaryDirectory.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: id))
        let server = MCPServerManager(
            port: .random(in: 20_000...45_000), defaults: defaults, keychain: MCPTokenKeychain(service: id)
        )
        defer {
            defaults.removePersistentDomain(forName: id)
            forgetToken(id)
            try? FileManager.default.removeItem(at: folder)
        }
        server.isEnabled = true
        await server.settle()
        try #require(server.isRunning, "\(server.lastError ?? "")")
        do {
            try await body(server, folder)
        } catch {
            server.isEnabled = false
            await server.settle()
            throw error
        }
        server.isEnabled = false
        await server.settle()
    }

    private func forgetToken(_ service: String) {
        for isProtected in [true, false] {
            SecItemDelete([
                kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecUseDataProtectionKeychain: isProtected,
            ] as CFDictionary)
        }
    }

    private func authorization(_ server: MCPServerManager) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(server.clientConfiguration.utf8)) as? [String: [String: Any]]
        let entry = try #require(object?["mcpServers"]?["libretto"] as? [String: Any])
        #expect(entry["type"] as? String == "http")
        #expect(entry["url"] as? String == server.endpoint)
        return try #require((entry["headers"] as? [String: String])?["Authorization"])
    }

    private func post(
        _ server: MCPServerManager, _ method: String, _ parameters: [String: Any] = [:],
        authorization: String? = nil, headers: [String: String] = [:]
    ) async throws -> (status: Int, body: [String: Any]) {
        var request = URLRequest(url: try #require(URL(string: server.endpoint)))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(try authorization ?? self.authorization(server), forHTTPHeaderField: "Authorization")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": parameters]
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, body ?? [:])
    }

    private func call(_ server: MCPServerManager, _ tool: String, _ arguments: [String: Any] = [:]) async throws -> Reply {
        let (status, body) = try await post(server, "tools/call", ["name": tool, "arguments": arguments])
        #expect(status == 200)
        let result = try #require(body["result"] as? [String: Any], "\(body)")
        let content = try #require(result["content"] as? [[String: Any]])
        return Reply(
            isError: result["isError"] as? Bool ?? false, texts: content.compactMap { $0["text"] as? String },
            images: content.compactMap { ($0["data"] as? String).flatMap { Data(base64Encoded: $0) } }
        )
    }

    /// Opens a window on a new file.
    private func open(_ name: String, in folder: URL, _ text: String) async throws -> Document {
        let url = folder.appending(path: name)
        let format = try #require(DocumentFile.Format(filename: name))
        let document = format == .word ? MarkdownReader.document(from: text)
            : try DocumentFile.read(Data(text.utf8), format: format)
        try DocumentFile.data(for: document, format: format).write(to: url)
        let (opened, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        return try #require(opened as? Document)
    }

    @Test("Introduces itself and lists its tools")
    func handshake() async throws {
        try await withServer { server, _ async throws in
            let (status, body) = try await post(server, "initialize", [
                "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"],
            ])
            #expect(status == 200)
            let info = (body["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
            #expect(info?["name"] as? String == "Libretto")
            let tools = (try await post(server, "tools/list").body["result"] as? [String: Any])?["tools"] as? [[String: Any]]
            #expect(tools?.count == MCPTools.all.count)
        }
    }

    @Test("Turns away requests without the token, and from web pages")
    func turningAway() async throws {
        try await withServer { server, _ async throws in
            #expect(try await post(server, "tools/list", authorization: "Bearer wrong").status == 401)
            #expect(try await post(server, "tools/list", headers: ["Origin": "https://example.com"]).status == 403)
        }
    }

    @Test("Lists, reads, finds in and draws an open document")
    func reading() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Report.docx", in: folder, report)
            defer { document.close() }
            let listed = try await call(server, "list_documents").object["open"] as? [[String: Any]]
            let path = try #require(listed?.compactMap { $0["document"] as? String }.first { $0.hasSuffix("/Report.docx") })

            #expect(try await call(server, "read_document", ["document": path]).texts.last == report)
            #expect(try await call(server, "read_document", ["document": path, "section": "Budget"]).texts.last
                == "## Budget\n\nSpend less on taxis.")
            let part = try await call(server, "read_document", ["document": path, "offset": 2, "limit": 6])
            #expect(part.texts.last == "Report")
            #expect(part.object["next_offset"] as? Int == 8)

            let outline = try await call(server, "get_outline", ["document": path])
            #expect(outline.object["headings"] as? [String] == ["# Report", "## Budget", "## Schedule"])
            let found = try await call(server, "find_in_document", ["document": path, "query": "TAXIS"])
            #expect(found.object["matches"] as? [String] == ["Budget › Spend less on taxis."])

            let page = try await call(server, "render_page", ["document": path])
            #expect(page.object["page_count"] as? Int == 1)
            #expect(NSImage(data: try #require(page.images.first)) != nil)
            #expect(try await call(server, "render_page", ["document": path, "page": 2]).isError)
        }
    }

    @Test("Each edit shows in the window and is undone on its own")
    func undoing() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Open.docx", in: folder, report)
            defer { document.close() }
            let path = try #require(document.fileURL?.path)
            let editor = try #require((document.windowControllers.first as? DocumentWindowController)?.editor)

            for (find, replacement) in [("Opening", "First"), ("taxis", "trains")] {
                let edited = try await call(server, "replace_text", [
                    "document": path, "find": find, "replacement": replacement,
                ])
                #expect(edited.object["has_unsaved_changes"] as? Bool == true)
            }
            #expect(editor.textView.string.contains("First words."))
            #expect(editor.textView.string.contains("trains"))
            document.undoManager?.undo()
            #expect(editor.textView.string.contains("First words."))
            #expect(editor.textView.string.contains("taxis"))
            document.undoManager?.undo()
            #expect(DocumentAutomation.text(of: document.content) == report)
        }
    }

    @Test("An edit is a step of its own, whatever the person did just before or does just after")
    func steps() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Steps.docx", in: folder, "Words.")
            defer { document.close() }
            let editor = try #require((document.windowControllers.first as? DocumentWindowController)?.editor)
            let undoManager = try #require(document.undoManager)
            @MainActor func text() -> String { DocumentAutomation.text(of: document.content) }
            @MainActor func append(_ text: String) throws {
                try document.automate { try DocumentAutomation.append(text, to: &$0, inSection: nil) }
            }

            // Nothing here waits, so all of it falls within one pass of the run loop.
            editor.insertPageBreak()
            let broken = document.content
            try append("Agent.")
            let edited = document.content
            undoManager.undo()
            #expect(document.content == broken)
            undoManager.undo()
            #expect(text() == "Words.")
            undoManager.redo()
            #expect(document.content == broken)
            undoManager.redo()
            #expect(document.content == edited)
            undoManager.undo()
            undoManager.undo()
            #expect(text() == "Words.")

            @MainActor func type(_ string: String) {
                editor.textView.insertText(string, replacementRange: NSRange(location: 0, length: 0))
                document.flushEditor?()
            }
            let start = Date.now
            type("a")
            // AppKit marks the document edited a moment later, and only then does typing join a run.
            for _ in 0..<50 where !document.isDocumentEdited { try await Task.sleep(for: .milliseconds(5)) }
            type("b")
            // As the server would once the person had stopped, had they stopped for less than a run lasts.
            var changed = document.content
            try DocumentAutomation.append("Agent.", to: &changed, inSection: nil)
            document.apply(changed, scope: .other)
            document.onReplace?(changed)
            type("c")
            #expect(Date.now.timeIntervalSince(start) < DocumentHistory.coalescingInterval)
            #expect(text() == "cbaWords.\n\nAgent.")
            undoManager.undo()
            #expect(text() == "baWords.\n\nAgent.")
            undoManager.undo()
            #expect(text() == "baWords.")
            undoManager.undo()
            #expect(text() == "Words.")
            for _ in 0..<3 { undoManager.redo() }
            #expect(text() == "cbaWords.\n\nAgent.")
            try await document.save(to: #require(document.fileURL), ofType: #require(document.fileType), for: .saveOperation)
            #expect(!document.isDocumentEdited)
        }
    }

    @Test("Saves and guards the file itself when it was opened through a link")
    func links() async throws {
        try await withServer { server, folder async throws in
            let file = folder.appending(path: "File.md"), link = folder.appending(path: "Link.md")
            let files = FileManager.default
            try Data(report.utf8).write(to: file)
            try files.createSymbolicLink(at: link, withDestinationURL: file)
            server.addFolder(folder)
            #expect(try await !call(server, "open_document", ["document": link.path]).isError)
            let document = try #require(NSDocumentController.shared.documents.compactMap { $0 as? Document }
                .first { $0.fileURL.map { MCPPath.isSame($0, file) } == true })
            defer {
                try? files.setAttributes([.immutable: false], ofItemAtPath: file.path)
                document.updateChangeCount(.changeCleared)
                document.close()
            }
            let edit = ["document": link.path, "text": "More"]
            for _ in 0..<2 {
                #expect(try await !call(server, "add_to_document", edit).isError)
                let saved = try await call(server, "save_document", ["document": link.path])
                #expect(!saved.isError, "\(saved.texts)")
            }
            #expect(try String(contentsOf: file, encoding: .utf8).components(separatedBy: "More").count == 3)
            #expect(try files.destinationOfSymbolicLink(atPath: link.path) == file.path)

            // A file can also become a link while its document is open.
            document.fileURL = link
            #expect(!document.isFileChangedElsewhere)
            try files.setAttributes([.modificationDate: Date.now.addingTimeInterval(60)], ofItemAtPath: file.path)
            #expect(document.isFileChangedElsewhere)
            #expect(try await call(server, "save_document", ["document": link.path]).isError)
            #expect(try await !call(server, "add_to_document", edit).isError)
            try files.setAttributes([.immutable: true], ofItemAtPath: file.path)
            #expect(try await call(server, "add_to_document", edit).isError)
        }
    }

    @Test("Saves wait for the ones before them, and check again after")
    func savesInOrder() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Notes.md", in: folder, report)
            defer { document.close() }
            let path = try #require(document.fileURL?.path)
            let type = try #require(document.fileType)
            let window = try #require(document.windowControllers.first?.window)
            let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
            sheet.isReleasedWhenClosed = false
            for _ in 0..<5 {
                #expect(try await !call(server, "add_to_document", ["document": path, "text": "X"]).isError)
                async let first = call(server, "save_document", ["document": path])
                async let second = call(server, "save_document", ["document": path])
                let replies = try await [first, second]
                #expect(replies.allSatisfy { !$0.isError }, "\(replies.map(\.texts))")
            }

            for isInterrupted in [false, true] {
                // Keeps a save of the person's from getting to the file.
                let release: () -> Void = await withCheckedContinuation { continuation in
                    document.performAsynchronousFileAccess { done in
                        nonisolated(unsafe) let done = done
                        continuation.resume(returning: done)
                    }
                }
                document.save(to: URL(filePath: path), ofType: type, for: .saveOperation) { #expect($0 == nil) }
                #expect(document.isBeingSaved)
                let waiting = Task { try await call(server, "save_document", ["document": path]) }
                try await Task.sleep(for: .milliseconds(300))
                #expect(document.isBeingSaved)
                if isInterrupted { window.beginSheet(sheet) { _ in } }
                release()
                let reply = try await waiting.value
                #expect(reply.isError == isInterrupted, "\(reply.texts)")
            }
            for _ in 0..<100 where document.isBeingSaved { try await Task.sleep(for: .milliseconds(20)) }
            #expect(!document.isBeingSaved)
            window.endSheet(sheet)
        }
    }

    @Test("Edits by section and saves to the file")
    func saving() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Notes.md", in: folder, report)
            defer { document.close() }
            let url = try #require(document.fileURL)
            let path = url.path
            #expect(try await !call(server, "add_to_document", ["document": path, "section": "Budget", "text": "Walk."]).isError)
            #expect(try await !call(server, "rewrite_document", ["document": path, "section": "Schedule", "text": "June."]).isError)
            let wanted = "# Report\n\nOpening words.\n\n## Budget\n\nSpend less on taxis.\n\nWalk.\n\n## Schedule\n\nJune."
            #expect(DocumentAutomation.text(of: document.content).trimmingCharacters(in: .newlines) == wanted)

            #expect(try await call(server, "replace_text", ["document": path, "find": "n", "replacement": "m"]).isError)
            #expect(try await call(server, "rewrite_document", ["document": path, "text": "Gone."]).isError)

            let saved = try await call(server, "save_document", ["document": path])
            #expect(saved.object["has_unsaved_changes"] as? Bool == false)
            #expect(try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .newlines) == wanted)
        }
    }

    @Test("Makes a document the person has to save, and reaches no other files")
    func limits() async throws {
        try await withServer { server, folder async throws in
            let made = try await call(server, "create_document", ["name": "Plan", "text": report])
            let id = try #require(made.object["document"] as? String)
            let document = try #require(NSDocumentController.shared.documents.compactMap { $0 as? Document }
                .first { $0.unsavedID == id })
            defer { document.close() }
            #expect(try await call(server, "read_document", ["document": id]).texts.last == report)
            #expect(try await call(server, "save_document", ["document": id]).isError)

            let closed = folder.appending(path: "Closed.md")
            try Data("Secret".utf8).write(to: closed)
            #expect(try await call(server, "read_document", ["document": closed.path]).isError)
            #expect(try await call(server, "open_document", ["document": closed.path]).isError)
        }
    }

    @Test("Opens documents in the allowed folders, and nothing outside them")
    func folders() async throws {
        try await withServer { server, base async throws in
            let folder = base.appending(path: "Work"), sibling = base.appending(path: "Work 2")
            let files = FileManager.default
            for directory in [folder.appending(path: "Sub"), sibling] {
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data("In".utf8).write(to: folder.appending(path: "Sub/In.md"))
            try Data("Out".utf8).write(to: sibling.appending(path: "Out.md"))
            try files.createSymbolicLink(at: folder.appending(path: "Leak.md"), withDestinationURL: sibling.appending(path: "Out.md"))
            try files.createSymbolicLink(at: folder.appending(path: "LeakFolder"), withDestinationURL: sibling)

            let inside = folder.appending(path: "Sub/In.md").path
            #expect(try await call(server, "open_document", ["document": inside]).isError)
            server.addFolder(folder)
            server.addFolder(folder)
            #expect(server.folders.count == 1)
            #expect(try await call(server, "list_documents").object["folders"] as? [String] == server.folders.map(\.path))

            let listed = try await call(server, "list_folder", ["folder": folder.path])
            #expect((listed.object["folders"] as? [String])?.map { ($0 as NSString).lastPathComponent } == ["Sub"])
            #expect(listed.object["document_count"] as? Int == 0)
            for path in [sibling.path, folder.path + "/../Work 2", folder.path + "/LeakFolder", "/", "Work"] {
                #expect(try await call(server, "list_folder", ["folder": path]).isError, "\(path)")
            }
            try Data("Hidden".utf8).write(to: folder.appending(path: ".Hidden.md"))
            try files.createDirectory(at: folder.appending(path: ".git"), withIntermediateDirectories: true)
            try Data("Hidden".utf8).write(to: folder.appending(path: ".git/In.md"))
            #expect(try await call(server, "list_folder", ["folder": folder.path + "/.git"]).isError)
            for path in ["/.Hidden.md", "/.git/In.md", "/../Work 2/Out.md", "/Leak.md", "/LeakFolder/Out.md", "/Missing.md"] {
                #expect(try await call(server, "open_document", ["document": folder.path + path]).isError, "\(path)")
            }

            let opened = try await call(server, "open_document", ["document": inside])
            #expect(!opened.isError, "\(opened.texts)")
            let id = try #require(opened.object["document"] as? String)
            let document = try #require(NSDocumentController.shared.documents.first { $0.fileURL?.path == id })
            defer { document.close() }
            #expect(try await !call(server, "add_to_document", ["document": id, "text": "More"]).isError)
            #expect(try await !call(server, "save_document", ["document": id]).isError)
            #expect(try String(contentsOf: folder.appending(path: "Sub/In.md"), encoding: .utf8).contains("More"))

            let copy: [String: Any] = ["document": id, "folder": folder.path, "format": "pdf", "name": "../Copy"]
            let exported = try await call(server, "export_document", copy)
            #expect((exported.object["path"] as? String)?.hasSuffix("/Work/..-Copy.pdf") == true)
            #expect(try await call(server, "export_document", copy).isError)
            #expect(try await call(server, "export_document", copy.merging(["folder": sibling.path]) { $1 }).isError)

            server.removeFolder(try #require(server.folders.first))
            #expect(try await call(server, "list_folder", ["folder": folder.path]).isError)
        }
    }

    @Test("Read-only mode refuses every tool that changes anything")
    func readOnly() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Notes.md", in: folder, report)
            defer { document.close() }
            let path = try #require(document.fileURL?.path)
            server.isReadOnly = true
            #expect(try await call(server, "list_documents").object["read_only"] as? Bool == true)
            #expect(try await !call(server, "read_document", ["document": path]).isError)
            let changing = MCPTools.all.filter { $0.annotations.readOnlyHint != true }.map(\.name)
            #expect(Set(changing) == [
                "create_document", "save_document", "export_document", "add_to_document", "replace_text", "rewrite_document",
            ])
            for name in changing {
                let reply = try await call(server, name, [
                    "document": path, "name": "New", "text": "X", "find": "Opening", "replacement": "X", "whole_document": true,
                ])
                #expect(reply.isError && reply.texts.first?.contains("read-only") == true, "\(name)")
            }
            #expect(DocumentAutomation.text(of: document.content) == report)
            server.isReadOnly = false
            #expect(try await !call(server, "add_to_document", ["document": path, "text": "X"]).isError)
        }
    }

    @Test("Keeps its settings and token, until the token is regenerated")
    func persistence() async throws {
        let id = "LibrettoTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        let folder = FileManager.default.temporaryDirectory.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: id)
            forgetToken(id)
            try? FileManager.default.removeItem(at: folder)
        }
        let port = UInt16.random(in: 20_000...45_000)
        func relaunched() -> MCPServerManager {
            MCPServerManager(port: port, defaults: defaults, keychain: MCPTokenKeychain(service: id))
        }
        let first = relaunched()
        #expect(!first.isEnabled && !first.isReadOnly && first.folders.isEmpty)
        first.isEnabled = true
        first.isReadOnly = true
        first.addFolder(folder)
        await first.settle()
        #expect(first.isRunning, "\(first.lastError ?? "")")
        let old = try authorization(first)
        first.regenerateToken()
        let new = try authorization(first)
        #expect(old != new)
        #expect(try await post(first, "tools/list", authorization: old).status == 401)
        #expect(try await post(first, "tools/list").status == 200)
        first.isEnabled = false
        first.isEnabled = true
        await first.settle()
        #expect(first.isRunning, "\(first.lastError ?? "")")
        #expect(try authorization(first) == new)

        let blocked = relaunched()
        #expect(blocked.isEnabled && blocked.isReadOnly && blocked.folders == first.folders)
        #expect(blocked.folders.first?.url != nil)
        blocked.startIfEnabled()
        await blocked.settle()
        #expect(!blocked.isRunning)
        #expect(blocked.lastError?.contains(String(port)) == true)

        first.isEnabled = false
        await first.settle()
        #expect(first.lastError == nil)
        let second = relaunched()
        second.isEnabled = true
        await second.settle()
        #expect(second.isRunning)
        #expect(try authorization(second) == new)
        second.isEnabled = false
        await second.settle()
    }

    @Test("Each of several clients gets its own answers, though all use the same request IDs")
    func sharedIDs() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Notes.md", in: folder, report)
            defer { document.close() }
            let path = try #require(document.fileURL?.path)
            let answers = try await withThrowingTaskGroup(of: (Int, String?).self) { group in
                for offset in 0..<12 {
                    group.addTask {
                        let part = try await call(server, "read_document", ["document": path, "offset": offset, "limit": 1])
                        return (offset, part.texts.last)
                    }
                }
                var answers: [Int: String] = [:]
                for try await (offset, text) in group { answers[offset] = text }
                return answers
            }
            #expect((0..<12).compactMap { answers[$0] }.joined() == report.prefix(12))
        }
    }

    @Test("Numbers no document has are refused or read as the end, not crashed on")
    func numbers() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Notes.md", in: folder, report)
            defer { document.close() }
            let path = try #require(document.fileURL?.path)
            for page: Any in [0, -1, Int.max, Int.min, 1e300, 1.5, "1"] {
                #expect(try await call(server, "render_page", ["document": path, "page": page]).isError, "\(page)")
            }
            let end = try await call(server, "read_document", ["document": path, "offset": Int.max, "limit": Int.max])
            #expect(!end.isError && end.texts.last == "")
            #expect(try await call(server, "read_document", ["document": path, "offset": Int.min, "limit": 1]).texts.last == "#")
            #expect(try await call(server, "read_document", ["document": path, "offset": -1e300]).isError)
        }
    }

    @Test("Waits for the person to stop typing, then works again")
    func typing() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Notes.md", in: folder, report)
            defer { document.close() }
            let path = try #require(document.fileURL?.path)
            let window = try #require(document.windowControllers.first?.window)
            let editor = try #require(window.firstResponder as? NSTextView)
            let edit = ["document": path, "text": "Added"]
            func isRefused() async throws -> Bool {
                let isEditRefused = try await call(server, "add_to_document", edit).isError
                let isSaveRefused = try await call(server, "save_document", ["document": path]).isError
                #expect(isEditRefused == isSaveRefused)
                return isEditRefused
            }
            #expect(try await !isRefused())

            editor.insertText("x", replacementRange: NSRange(location: 0, length: 0))
            #expect(try await isRefused())
            #expect(try await call(server, "create_document", ["name": "New"]).isError)
            #expect(try await !call(server, "read_document", ["document": path]).isError)
            try await Task.sleep(for: .seconds(TypingMonitor.pause + 0.2))
            #expect(try await !isRefused())

            editor.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
            try await Task.sleep(for: .seconds(TypingMonitor.pause + 0.2))
            #expect(editor.hasMarkedText())
            #expect(try await isRefused())
            editor.insertText("可", replacementRange: editor.markedRange())
            try await Task.sleep(for: .seconds(TypingMonitor.pause + 0.2))
            #expect(try await !isRefused())
            let text = DocumentAutomation.text(of: document.content)
            #expect(text.hasPrefix("可"))
            document.undoManager?.undo()
            #expect(DocumentAutomation.text(of: document.content) + "\n\nAdded" == text)

            let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
            sheet.isReleasedWhenClosed = false
            window.beginSheet(sheet) { _ in }
            #expect(try await isRefused())
            #expect(try await call(server, "create_document", ["name": "New"]).isError)
            #expect(try await call(server, "open_document", ["document": path]).isError)
            window.endSheet(sheet)
            #expect(try await !isRefused())
        }
    }

    @Test("Leaves locked documents, and files changed by something else, as they are")
    func protectedFiles() async throws {
        try await withServer { server, folder async throws in
            let locked = try await open("Locked.md", in: folder, report)
            let url = try #require(locked.fileURL)
            defer {
                try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
                locked.close()
            }
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
            #expect(try await call(server, "add_to_document", ["document": url.path, "text": "X"]).isError)
            #expect(try await call(server, "save_document", ["document": url.path]).isError)
            #expect(DocumentAutomation.text(of: locked.content) == report)

            let changed = try await open("Changed.md", in: folder, report)
            defer { changed.close() }
            let file = try #require(changed.fileURL)
            #expect(try await !call(server, "add_to_document", ["document": file.path, "text": "X"]).isError)
            try Data("Theirs".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(60)], ofItemAtPath: file.path)
            #expect(try await call(server, "save_document", ["document": file.path]).isError)
            #expect(try String(contentsOf: file, encoding: .utf8) == "Theirs")
            changed.updateChangeCount(.changeCleared)
        }
    }

    @Test("Copies never replace a file, however it is reached")
    func copies() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Report.md", in: folder, report)
            defer { document.close() }
            let path = try #require(document.fileURL?.path)
            let files = FileManager.default
            let before = try Data(contentsOf: folder.appending(path: "Report.md"))
            server.addFolder(folder)
            let outside = folder.appending(path: "Nowhere.md")
            try files.createSymbolicLink(at: folder.appending(path: "Dangling.md"), withDestinationURL: outside)
            try files.createSymbolicLink(at: folder.appending(path: "Link.md"), withDestinationURL: folder.appending(path: "Report.md"))
            func export(_ name: String) async throws -> Bool {
                try await !call(server, "export_document", [
                    "document": path, "folder": folder.path, "format": "md", "name": name,
                ]).isError
            }
            for name in ["Report", "REPORT", "Link", "Dangling"] { #expect(try await !export(name), "\(name)") }
            #expect(!files.fileExists(atPath: outside.path))
            #expect(try Data(contentsOf: folder.appending(path: "Report.md")) == before)

            let written = try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<6 { group.addTask { try await export("Copy") } }
                var written = 0
                for try await isWritten in group where isWritten { written += 1 }
                return written
            }
            #expect(written == 1)
        }
    }

    @Test("Lists a folder once, however its path is written")
    func folderPaths() async throws {
        try await withServer { server, base async throws in
            let folder = base.appending(path: "Work", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            server.addFolder(folder)
            server.addFolder(URL(filePath: folder.path, directoryHint: .notDirectory))
            server.addFolder(base.appending(path: "WORK"))
            #expect(server.folders.count == 1)
            let saved = try JSONSerialization.data(withJSONObject: [
                "path": folder.path + "/", "bookmark": try #require(server.folders.first).bookmark.base64EncodedString(),
            ])
            #expect(try JSONDecoder().decode(MCPFolder.self, from: saved) == server.folders.first)

            #expect(MCPPath.location("Work") == nil && MCPPath.location("~other/Work") == nil)
            let home = try #require(MCPPath.location("~/Work")).path
            #expect(home.hasSuffix("/Work") && !home.contains("~") && !home.contains("/Containers/"))
            let link = folder.appending(path: "Gone")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base.appending(path: "Missing"))
            for path in [link.path, link.path + "/"] {
                #expect(try MCPPath.item(at: #require(MCPPath.location(path)), in: folder) == nil)
            }
            #expect(try await call(server, "list_folder", ["folder": folder.path]).object["document_count"] as? Int == 0)
        }
    }

    @Test("A folder renamed while the server runs is given by its new name")
    func renamedFolder() async throws {
        try await withServer { server, base async throws in
            let folder = base.appending(path: "Work"), renamed = base.appending(path: "Renamed")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(report.utf8).write(to: folder.appending(path: "In.md"))
            server.addFolder(folder)
            try FileManager.default.moveItem(at: folder, to: renamed)
            let listed = try #require(try await call(server, "list_documents").object["folders"] as? [String])
            #expect(listed.map { ($0 as NSString).lastPathComponent } == ["Renamed"])
            let inside = try await call(server, "list_folder", ["folder": try #require(listed.first)])
            #expect(inside.object["document_count"] as? Int == 1)
            #expect(try await call(server, "list_folder", ["folder": folder.path]).isError)
        }
    }

    @Test("Access to a document's folder ends when it closes, once any save is done")
    func access() async throws {
        try await withServer { server, folder async throws in
            for name in ["One.md", "Two.md"] { try Data(report.utf8).write(to: folder.appending(path: name)) }
            server.addFolder(folder)
            @MainActor func opened(_ name: String) async throws -> Document {
                let path = try #require(MCPPath.resolve(folder.appending(path: name))).path
                #expect(try await !call(server, "open_document", ["document": path]).isError)
                return try #require(NSDocumentController.shared.documents.first { $0.fileURL?.path == path } as? Document)
            }
            let document = try await opened("One.md")
            weak let access = document.access
            #expect(access != nil)
            let again = try await opened("One.md")
            #expect(again === document)
            #expect(document.access === access)

            await withCheckedContinuation { continuation in
                document.save(to: document.fileURL!, ofType: document.fileType!, for: .saveOperation) { _ in
                    #expect(access != nil)
                    continuation.resume()
                }
                document.close()
            }
            #expect(document.access == nil)
            for _ in 0..<40 where access != nil { try await Task.sleep(for: .milliseconds(50)) }
            #expect(access == nil)
        }
    }

    @Test("A cancelled call changes nothing")
    func cancellation() async throws {
        try await withServer { server, folder async throws in
            let document = try await open("Notes.md", in: folder, report)
            defer { document.close() }
            let path = try #require(document.fileURL?.path)
            let work = Task { await MCPTools.call(
                .init(name: "add_to_document", arguments: ["document": .string(path), "text": "Late"]), on: server
            ) }
            work.cancel()
            #expect(await work.value.isError == true)
            #expect(DocumentAutomation.text(of: document.content) == report)
        }
    }
}
