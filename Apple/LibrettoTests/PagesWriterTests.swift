import CoreGraphics
import Foundation
import Testing
@testable import Libretto
@testable import LibrettoEngine

/// Saves edits to Pages documents back into them.
@Suite("Pages writing")
struct PagesWriterTests {
    static func data(_ name: String) -> Data {
        try! Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Resources/\(name)"))
    }

    @Test func changeTableHeaders() throws {
        var document = try PagesReader.document(from: Self.data("Sample.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        for count in [1, 2, 0] {
            guard case .table(var table) = document.body[index] else { Issue.record("Missing table"); return }
            if count == 2 { TableEditing.addRow(to: &table) }
            for row in table.rows.indices where table.rows[row].isHeader != (row < count) {
                TableEditing.setHeader(in: &table, row: row, row < count)
            }
            document.body[index] = .table(table)
            #expect(!PagesWriter.hasUnsavableChanges(document))
            document = try PagesReader.document(from: PagesWriter.data(for: document))
            guard case .table(let saved) = document.body[index] else { Issue.record("Missing table"); return }
            #expect(saved.rows.map(\.isHeader) == table.rows.map(\.isHeader))
            let word = try DOCXReader.document(from: DOCXWriter.data(from: document))
            let exported = word.body.compactMap { block -> Table? in
                if case .table(let item) = block { return item }
                return nil
            }
            #expect(exported.first?.rows.map(\.isHeader) == table.rows.map(\.isHeader))
            #expect(saved.rows.map { $0.cells.map(\.plainText) } == table.rows.map { $0.cells.map(\.plainText) })
        }
    }

    @Test func deleteRowsAndColumns() throws {
        var document = try PagesReader.document(from: Self.data("Sample.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index] else { return }
        let source = try #require(document.pagesSource?.body)
        let removed = table.rows[0].cells + [table.rows[1].cells[0]]
        let retired = removed.compactMap { source.cellStorage[$0.id] }
        try #require(retired.count == 3)
        TableEditing.deleteRow(in: &table, at: 0)
        TableEditing.deleteColumn(in: &table, at: 0)
        TableEditing.setText("Kept", row: 0, cell: 0, in: &table)
        document.body[index] = .table(table)
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let data = try PagesWriter.data(for: document)
        let archive = try IWorkArchive(files: ZipArchive.entries(in: data))
        for id in retired { #expect(archive[id] == nil) }
        let model = try #require(archive.objects(ofType: PagesReader.Types.tableModel).first?.object.message)
        let identifiers = try #require(archive[model.reference(46)]?.message)
        for field in [1, 4] {
            #expect(identifiers.messages(field).count == 1)
            #expect(identifiers.uints(field + 1) == [0])
            #expect(identifiers.uints(field + 2) == [0])
        }
        #expect(archive.objects(ofType: 6306).count == 4)
        let result = try PagesReader.document(from: data)
        guard case .table(let saved) = result.body[index] else { Issue.record("Missing table"); return }
        #expect(saved.rows.map { $0.cells.map(\.plainText) } == [["Kept"]])
        #expect(saved.gridColumns == table.gridColumns)
    }

    @Test func deletingSharedString() throws {
        var document = try PagesReader.document(from: Self.data("SharedCells.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index] else { return }
        let cell = try #require(document.pagesSource?.body?.stringCells[table.rows[0].cells[1].id])
        TableEditing.deleteColumn(in: &table, at: 0)
        document.body[index] = .table(table)
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let files = try PagesWriter.files(for: document)
        let archive = try IWorkArchive(files: files)
        let item = try #require(archive[cell.list]?.message.messages(3).first { $0.uint(1) == cell.key })
        #expect(item.uint(2) == 1)
        #expect(item.string(3) == "Shared")
        let result = try PagesReader.document(fromFiles: files)
        guard case .table(let saved) = result.body[index] else { Issue.record("Missing table"); return }
        #expect(saved.rows[0].cells[0].plainText == "Shared")
    }

    @Test func resizeTableRegions() throws {
        let sample = try PagesReader.document(from: Self.data("Sample.pages"))
        var files = try PagesWriter.files(for: sample)
        let archive = try IWorkArchive(files: files)
        let (id, object) = try #require(archive.objects(ofType: PagesReader.Types.tableModel).first)
        let path = try #require(archive.locations[id])
        var file = try IWorkArchiveFile(#require(files[path]), name: path)
        var model = object.message
        for field in [10, 11, 13] { model.set(field, .varint(1)) }
        file.replace(id, with: model, references: file.references(id))
        files[path] = file.data
        var document = try PagesReader.document(fromFiles: files)
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index] else { return }
        func save(headers: UInt64, footers: UInt64) throws {
            document.body[index] = .table(table)
            try #require(!PagesWriter.hasUnsavableChanges(document))
            let data = try PagesWriter.data(for: document)
            let saved = try IWorkArchive(files: ZipArchive.entries(in: data))
            let metadata = try #require(saved[id]?.message)
            #expect(metadata.uint(10) == headers)
            #expect(metadata.uint(11) == footers)
            #expect(metadata.uint(13) == (headers == 0 ? 0 : 1))
            document = try PagesReader.document(from: data)
            guard case .table(let read) = document.body[index] else { Issue.record("Lost table"); return }
            #expect(read.rows.map { $0.cells.map(\.plainText) } == table.rows.map { $0.cells.map(\.plainText) })
            #expect(read.rows.map(\.isHeader) == table.rows.map(\.isHeader))
            table = read
        }

        var bad = table
        TableEditing.deleteColumn(in: &bad, at: 1)
        document.body[index] = .table(bad)
        #expect(PagesWriter.hasUnsavableChanges(document))
        bad = table
        TableEditing.merge(in: &bad, rows: 0...0, columns: 0...1)
        document.body[index] = .table(bad)
        #expect(PagesWriter.hasUnsavableChanges(document))
        bad = table
        TableEditing.merge(in: &bad, rows: 0...1, columns: 1...1)
        document.body[index] = .table(bad)
        #expect(PagesWriter.hasUnsavableChanges(document))

        TableEditing.insertRow(in: &table, at: 0, below: true)
        TableEditing.setHeader(in: &table, row: 0, true)
        try save(headers: 1, footers: 1)
        TableEditing.insertRow(in: &table, at: 0, below: false)
        TableEditing.insertColumn(in: &table, at: 0, after: false)
        TableEditing.insertRow(in: &table, at: 3, below: true)
        TableEditing.setText("Total", row: 4, cell: 1, in: &table)
        try save(headers: 2, footers: 2)
        #expect(table.rows.map(\.isHeader) == [true, true, false, false, false])
        for n in [1, 0] {
            TableEditing.deleteRow(in: &table, at: 0)
            TableEditing.deleteColumn(in: &table, at: 0)
            TableEditing.deleteRow(in: &table, at: table.rows.count - 1)
            try save(headers: UInt64(n), footers: UInt64(n))
        }
    }

    @Test func resizeAcrossTileBoundary() throws {
        var document = try PagesReader.document(from: Self.data("Sample.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index] else { return }
        func save(_ lengths: [UInt64]) throws -> [UInt64] {
            document.body[index] = .table(table)
            try #require(!PagesWriter.hasUnsavableChanges(document))
            let data = try PagesWriter.data(for: document)
            let archive = try IWorkArchive(files: ZipArchive.entries(in: data))
            let (modelID, model) = try #require(archive.objects(ofType: PagesReader.Types.tableModel).first)
            let tileIDs = try #require(model.message.message(4)?.message(3)?.messages(1).compactMap { $0.reference(2) })
            #expect(tileIDs.compactMap { archive[$0]?.message.uint(4) } == lengths)
            let path = try #require(archive.locations[modelID])
            let file = try IWorkArchiveFile(#require(archive.files[path]), name: path)
            let metadata = try #require(archive.objects(ofType: 11006).first?.object.message)
            let components = metadata.messages(3)
            let owner = try #require(components.first { ($0.string(3) ?? $0.string(2)) == "CalculationEngine" })
            for id in tileIDs {
                #expect(file.references(modelID).contains(id))
                #expect(owner.messages(6).contains { $0.uint(1) == id })
                #expect(components.contains { $0.uint(1) == id })
                #expect(archive[id]?.message.messages(5).first?.uint(1) == 0)
            }
            document = try PagesReader.document(from: data)
            guard case .table(let read) = document.body[index] else { Issue.record("Lost table"); return [] }
            #expect(read.rows.map { $0.cells.map(\.plainText) } == table.rows.map { $0.cells.map(\.plainText) })
            table = read
            return tileIDs
        }

        for _ in table.rows.count..<257 { TableEditing.insertRow(in: &table, at: 0, below: true) }
        TableEditing.setText("Boundary", row: 255, cell: 1, in: &table)
        var uncertain = document
        uncertain.body[index] = .table(table)
        uncertain.pagesSource?.body?.retileableTables.remove(table.id)
        #expect(PagesWriter.hasUnsavableChanges(uncertain))
        let ids = try save([256, 1])
        let last = try #require(ids.last)
        TableEditing.insertColumn(in: &table, at: 0, after: true)
        TableEditing.setText("追加", row: 256, cell: 1, in: &table)
        #expect(try save([256, 1]) == ids)
        TableEditing.deleteRow(in: &table, at: 1)
        #expect(try save([256]) == Array(ids.prefix(1)))
        let source = try #require(document.pagesSource)
        let final = try IWorkArchive(files: source.files())
        #expect(final[last] == nil)
        let components = try #require(final.objects(ofType: 11006).first?.object.message.messages(3))
        #expect(!components.contains { $0.uint(1) == last || $0.messages(6).contains { $0.uint(1) == last } })
    }

    @Test func wideRecordOffsets() throws {
        var files = try PagesWriter.files(for: PagesReader.document(from: Self.data("Sample.pages")))
        let archive = try IWorkArchive(files: files)
        let model = try #require(archive.objects(ofType: PagesReader.Types.tableModel).first?.object.message)
        let id = try #require(model.message(4)?.message(3)?.message(1)?.reference(2))
        let path = try #require(archive.locations[id])
        var file = try IWorkArchiveFile(#require(files[path]), name: path)
        var tile = try #require(file.message(id))
        var rows = tile.messages(5)
        for i in rows.indices {
            for field in [4, 7] {
                var offsets = Array(try #require(rows[i].bytes(field)))
                for j in stride(from: 0, to: offsets.count, by: 2) {
                    let start = Int(offsets[j]) | Int(offsets[j + 1]) << 8
                    if start == 0xffff { continue }
                    try #require(start.isMultiple(of: 4))
                    offsets[j] = UInt8(truncatingIfNeeded: start / 4)
                    offsets[j + 1] = UInt8(start >> 10)
                }
                rows[i].set(field, .bytes(offsets[...]))
            }
            rows[i].set(8, .varint(1))
        }
        tile.replace(5, withMessages: rows)
        file.replace(id, with: tile, references: file.references(id))
        files[path] = file.data
        var document = try PagesReader.document(fromFiles: files)
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index] else { return }
        TableEditing.insertColumn(in: &table, at: 0, after: true)
        TableEditing.setText("Wide", row: 1, cell: 1, in: &table)
        document.body[index] = .table(table)
        try #require(!PagesWriter.hasUnsavableChanges(document))
        let saved = try PagesReader.document(from: PagesWriter.data(for: document))
        guard case .table(let result) = saved.body[index] else { Issue.record("Lost table"); return }
        #expect(result.rows.map { $0.cells.map(\.plainText) } == table.rows.map { $0.cells.map(\.plainText) })
    }

    @Test func insertedRowsAndColumns() throws {
        var document = try PagesReader.document(from: Self.data("Sample.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index] else { return }
        TableEditing.insertRow(in: &table, at: 0, below: true)
        TableEditing.insertColumn(in: &table, at: 0, after: true)
        TableEditing.setText("追加 🎵", row: 1, cell: 1, in: &table)
        TableEditing.setText("Edited", row: 2, cell: 2, in: &table)
        document.body[index] = .table(table)
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let data = try PagesWriter.data(for: document)
        var again = try PagesReader.document(from: data)
        guard case .table(var saved) = again.body[index] else { Issue.record("Missing table"); return }
        #expect(saved.rows.map { $0.cells.map(\.plainText) } == table.rows.map { $0.cells.map(\.plainText) })
        #expect(saved.gridColumns == table.gridColumns)
        #expect(saved.rows[1].cells[0].shadingHex == table.rows[0].cells[0].shadingHex)
        let archive = try IWorkArchive(files: ZipArchive.entries(in: data))
        let model = try #require(archive.objects(ofType: PagesReader.Types.tableModel).first?.object.message)
        let identifiers = try #require(archive[model.reference(46)]?.message)
        for field in [1, 4] {
            let positions = identifiers.uints(field + 1)
            let lookup = identifiers.uints(field + 2)
            try #require(positions.sorted() == [0, 1, 2] && lookup.sorted() == [0, 1, 2])
            #expect(lookup.map { positions[Int($0)] } == [0, 1, 2])
        }
        let strokes = try #require(archive[model.reference(49)]?.message)
        for field in 4...7 {
            let layers = strokes.messages(field).compactMap { archive[$0.uint(1)]?.message }
            #expect(layers.map { $0.uint(1) } == [0, 1, 2])
            #expect(layers.allSatisfy { $0.message(2)?.uint(2) == 3 })
        }
        TableEditing.setText("New", row: 1, cell: 0, in: &saved)
        TableEditing.insertRow(in: &saved, at: 0, below: false)
        again.body[index] = .table(saved)
        #expect(!PagesWriter.hasUnsavableChanges(again))
        let reopened = try PagesReader.document(from: PagesWriter.data(for: again))
        guard case .table(let final) = reopened.body[index] else { Issue.record("Missing table"); return }
        #expect(final.rows.map { $0.cells.map(\.plainText) } == saved.rows.map { $0.cells.map(\.plainText) })
    }

    @Test func editCenterHeaderSlot() throws {
        let source = try PagesReader.document(from: Self.data("Sample.pages"))
        var files = try PagesWriter.files(for: source)
        let archive = try IWorkArchive(files: files)
        let masters = archive.objects(ofType: PagesReader.Types.pageMaster)
        let slots = try #require(masters.map { $0.object.message.messages(1).map { $0.uint(1) } }.first { ids in
            ids.contains { archive[$0]?.message.strings(3).first == "Header text" }
        })
        for (id, label) in zip(slots, ["Left", "Center", "Right"]) {
            let path = try #require(archive.locations[id])
            var file = try IWorkArchiveFile(#require(files[path]), name: path)
            var storage = try #require(file.message(id))
            storage.set(3, .bytes(Array(label.utf8)[...]))
            file.replace(id, with: storage, references: file.references(id))
            files[path] = file.data
        }
        var document = try PagesReader.document(fromFiles: files)
        let field = try #require(document.marginFields.first { $0.value == "Center" })
        let changed = document.editInspectorField(field.id, value: "長い🗓️表題")
        #expect(changed)
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let saved = try PagesReader.document(from: PagesWriter.data(for: document))
        #expect(saved.headerFooters.values.contains { $0.text == "Left\t長い🗓️表題\tRight" })
        #expect(saved.headerFooters.values.contains { $0.text == "Footer text" })
    }

    @Test func pageFieldsInFooter() throws {
        var document = try PagesReader.document(from: Self.data("Fields.pages"))
        let labels = document.marginFields
        #expect(labels.map(\.value) == ["Page ", " of "])
        let first = try #require(labels.first)
        let last = try #require(labels.last)
        let placeholder = document.editInspectorField(first.id, value: "{PAGE}")
        #expect(!placeholder)
        let tab = document.editInspectorField(first.id, value: "a\tb")
        #expect(!tab)
        let prefix = document.editInspectorField(first.id, value: "📘 第")
        #expect(prefix)
        let separator = document.editInspectorField(last.id, value: "頁 / 全")
        #expect(separator)
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let files = try PagesWriter.files(for: document)
        let saved = try PagesReader.document(fromFiles: files)
        let footer = try #require(saved.headerFooters.values.first)
        #expect(footer.resolved(page: 7, of: 22) == "📘 第7頁 / 全22")
        let archive = try IWorkArchive(files: files)
        let margin = try #require(saved.pagesSource?.body?.margins.values.first?[0])
        let storage = try #require(archive[margin.id]?.message)
        #expect(storage.message(9)?.messages(1).map { $0.uint(1) } == [4, 10])
        #expect(storage.message(8)?.messages(1).map { $0.uint(1) } == [0, 4, 5, 10])
        let id = try #require(document.headerFooters.keys.first)
        document.headerFooters[id]?.text = "Page {NUMPAGES} of {PAGE}"
        #expect(PagesWriter.hasUnsavableChanges(document))
    }

    @Test(arguments: ["Sample.pages", "FloatingObjects.pages", "Layout.pages"])
    func replacePicture(_ file: String) throws {
        var document = try PagesReader.document(from: Self.data(file))
        let original = try #require(PagesWriter.pictures(document).values.first)
        let oldData = try #require(document.package.addedMedia[original.relationshipID]?.data)
        let sample = try PagesReader.document(from: Self.data(file == "Sample.pages" ? "Layout.pages" : "Sample.pages"))
        let media = try #require(sample.package.addedMedia.values.first)
        let field = try #require(document.pictureFields.first { $0.kind == .picture })
        let changed = document.editInspectorField(field.id, value: media.data.base64EncodedString())
        #expect(changed)
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let files = try PagesWriter.files(for: document)
        #expect(!files.values.contains(oldData))
        let exported = try ZipArchive.entries(in: DOCXWriter.data(from: document))
        #expect(!exported.values.contains(oldData))
        #expect(exported.values.contains(media.data))
        let archive = try IWorkArchive(files: files)
        let restored = try PagesReader.document(from: archive)
        let picture = try #require(PagesWriter.pictures(restored).values.first)
        #expect(picture.width == original.width && picture.height == original.height)
        #expect(restored.package.addedMedia[picture.relationshipID]?.data == media.data)
        let image = try #require(archive.objects(ofType: PagesReader.Types.image).first)
        let id = try #require(image.object.message.reference(11))
        let metadata = try #require(archive.objects(ofType: 11006).first?.object.message)
        let record = try #require(metadata.messages(4).first { $0.uint(1) == id })
        let digest = try #require(record.bytes(2)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == (file == "Sample.pages" ? "a1423fe22f209b8b992c1db4472c89da99945bcc" : "e169c59d1bded07aa206b40379a5ea891c2eb2dd"))
        #expect(record.uint(18) == media.data.count)
    }

    @Test(arguments: ["Layout.pages", "Sample.pages", "MaskLayout.pages", "MaskSample.pages"])
    func cropPicture(_ file: String) throws {
        var document = try PagesReader.document(from: Self.data(file))
        let before = try #require(PagesWriter.pictures(document).values.first)
        let originalWidth = before.width / (1 - before.crop.left - before.crop.right)
        for percent in [25, 0] {
            let fields = document.pictureFields
            for edge in ["Left", "Top", "Right", "Bottom"] {
                let field = try #require(fields.first { $0.id.hasSuffix("/crop" + edge) })
                let changed = document.editInspectorField(field.id, value: String(percent))
                #expect(changed)
            }
            #expect(!PagesWriter.hasUnsavableChanges(document))
            let files = try PagesWriter.files(for: document)
            let archive = try IWorkArchive(files: files)
            #expect(archive.objects(ofType: PagesReader.Types.mask).count == 1)
            let image = try #require(archive.objects(ofType: PagesReader.Types.image).first)
            let mask = try #require(image.object.message.reference(5))
            #expect(archive[mask]?.message.message(1)?.reference(2) == image.identifier)
            let path = try #require(archive.locations[image.identifier])
            let stream = try IWorkArchiveFile(#require(files[path]), name: path)
            #expect(stream.references(image.identifier).contains(mask))
            document = try PagesReader.document(fromFiles: files)
            let current = try #require(PagesWriter.pictures(document).values.first)
            let fraction = Double(percent) / 100
            #expect(current.crop == ImageCrop(left: fraction, top: fraction, right: fraction, bottom: fraction))
            #expect(current.width == originalWidth * (1 - 2 * fraction))
            #expect(current.pictureStyle?.outline == before.pictureStyle?.outline)
            if before.isFloating {
                #expect(current.horizontalOffset == before.horizontalOffset)
                #expect(current.verticalOffset == before.verticalOffset)
            }
        }
    }

    @Test(arguments: ["MaskLayout.pages", "MaskSample.pages"])
    func maskedPicture(_ file: String) throws {
        var document = try PagesReader.document(from: Self.data(file))
        let original = try #require(PagesWriter.pictures(document).values.first)
        #expect(original.width == 90 && original.height == 30)
        #expect(original.crop == ImageCrop(left: 0.125, top: 0.25, right: 0.125, bottom: 0.25))
        #expect(original.pictureStyle?.outline?.elements.count == 5)
        for i in document.body.indices {
            guard case .paragraph(var paragraph) = document.body[i] else { continue }
            for j in paragraph.inlines.indices where paragraph.inlines[j].content == .image(original) {
                var picture = original
                picture.width = 180
                picture.height = 90
                if picture.isFloating { picture.horizontalOffset = 101; picture.verticalOffset = 99 }
                paragraph.inlines[j].content = .image(picture)
            }
            document.body[i] = .paragraph(paragraph)
        }
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let saved = try PagesReader.document(from: PagesWriter.data(for: document))
        let word = try DOCXReader.document(from: DOCXWriter.data(from: saved))
        for reopened in [saved, word] {
            let picture = try #require(PagesWriter.pictures(reopened).values.first)
            #expect(picture.width == 180 && picture.height == 90)
            #expect(picture.crop == original.crop)
            #expect(picture.pictureStyle?.outline?.elements.count == 5)
            #expect(picture.clickRelationshipID != nil)
            if original.isFloating { #expect(picture.horizontalOffset == 101 && picture.verticalOffset == 99) }
            let bitmap = try #require(ImageStore().image(for: picture, in: reopened.package)?.cgImage)
            var pixels = [UInt8](repeating: 0, count: 400)
            try pixels.withUnsafeMutableBytes { buffer in
                let context = try #require(CGContext(data: buffer.baseAddress, width: 10, height: 10, bitsPerComponent: 8,
                                                     bytesPerRow: 40, space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(bitmap, in: CGRect(x: 0, y: 0, width: 10, height: 10))
            }
            #expect(pixels[3] == 0 && pixels[399] == 0 && pixels[223] > 240)
        }
    }

    @Test func adjustedPictureData() throws {
        var document = try PagesReader.document(from: Self.data("Adjusted.pages"))
        let source = try IWorkArchive(files: PagesWriter.files(for: document))
        let image = try #require(source.objects(ofType: PagesReader.Types.image).first)
        let display = try #require(image.object.message.reference(15))
        let adjusted = try #require(source.dataFile(display)?.data)
        #expect(document.package.addedMedia.values.first?.data == adjusted)
        let word = try ZipArchive.entries(in: DOCXWriter.data(from: document))
        #expect(word.values.contains(adjusted))
        let alt = try #require(document.pictureFields.first { $0.id.hasSuffix("/alt") })
        let edited = document.editInspectorField(alt.id, value: "Adjusted")
        #expect(edited)
        let preserved = try IWorkArchive(files: PagesWriter.files(for: document))
        let versions = PagesPicture.assets(in: image.object.message)
        for id in versions { #expect(preserved.dataFile(id)?.data == source.dataFile(id)?.data) }
        #expect(preserved[image.identifier]?.message.message(14)?.bool(13) == true)
        let replacement = try #require(PagesReader.document(from: Self.data("FloatingObjects.pages")).package.addedMedia.values.first?.data)
        let field = try #require(document.pictureFields.first { $0.kind == .picture })
        let replaced = document.editInspectorField(field.id, value: replacement.base64EncodedString())
        #expect(replaced)
        let saved = try IWorkArchive(files: PagesWriter.files(for: document))
        let object = try #require(saved[image.identifier]?.message)
        let current = try #require(object.reference(11))
        #expect(saved.dataFile(current)?.data == replacement)
        #expect(PagesPicture.assets(in: object) == [current])
        #expect(!object.has(14))
        let obsolete = Set(versions).subtracting([current])
        let metadata = try #require(saved.objects(ofType: 11006).first?.object.message)
        let referenced = metadata.messages(3).flatMap { $0.messages(7).map { $0.uint(1) } }
        #expect(obsolete.isDisjoint(with: referenced))
        #expect(obsolete.isDisjoint(with: metadata.messages(4).map { $0.uint(1) }))
        for id in versions {
            let name = try #require(source.dataFile(id)?.name)
            #expect(saved.files["Data/" + name] == nil)
        }
        let path = try #require(saved.locations[image.identifier])
        let file = try IWorkArchiveFile(#require(saved.files[path]), name: path)
        let header = try #require(file.objects.first { $0.identifier == image.identifier }?.header)
        #expect(header.message(2)?.uints(6) == [current])
    }

    @Test(arguments: ["Layout.pages", "Adjusted.pages"])
    func sharedPictureData(_ name: String) throws {
        let original = try PagesReader.document(from: Self.data(name))
        var files = try PagesWriter.files(for: original)
        let archive = try IWorkArchive(files: files)
        let first = try #require(archive.objects(ofType: PagesReader.Types.image).first)
        let asset = try #require(first.object.message.reference(11))
        let path = try #require(archive.locations[first.identifier])
        var file = try IWorkArchiveFile(#require(files[path]), name: path)
        let other = (archive.objects.keys.max() ?? 0) + 1
        let refs = file.references(first.identifier)
        file.append(other, type: UInt64(PagesReader.Types.image), version: [1], message: first.object.message, references: refs)
        let shared = PagesPicture.assets(in: first.object.message)
        file.replace(other, with: first.object.message, references: refs, dataReferences: shared)
        let root = try #require(archive.objects(ofType: PagesReader.Types.document).first?.object.message)
        let id = try #require(root.reference(3))
        var placement = try #require(file.message(id))
        var pages = placement.messages(1)
        var entry = try #require(pages.first?.messages(4).first { $0.reference(1) == first.identifier })
        entry.set(1, message: .reference(other))
        pages[0].append(4, message: entry)
        placement.replace(1, withMessages: pages)
        file.replace(id, with: placement, references: file.references(id) + [other])
        files[path] = file.data
        var document = try PagesReader.document(fromFiles: files)
        let fields = document.pictureFields.filter { $0.kind == .picture }
        try #require(fields.count == 2)
        let data = try #require(PagesReader.document(from: Self.data("Sample.pages")).package.addedMedia.values.first?.data)
        let changed = document.editInspectorField(fields[0].id, value: data.base64EncodedString())
        #expect(changed)
        let saved = try IWorkArchive(files: PagesWriter.files(for: document))
        let replacement = try #require(saved[first.identifier]?.message.reference(11))
        #expect(replacement != asset)
        #expect(saved[other]?.message.reference(11) == asset)
        for id in shared { #expect(saved.dataFile(id)?.data == archive.dataFile(id)?.data) }
        #expect(saved.dataFile(replacement)?.data == data)
        let written = try IWorkArchiveFile(#require(saved.files[path]), name: path)
        let header = try #require(written.objects.first { $0.identifier == first.identifier }?.header)
        #expect(header.message(2)?.uints(6) == [replacement])
    }

    @Test(arguments: ["Sample.pages", "FloatingObjects.pages", "Layout.pages"])
    func pictureMetadata(_ file: String) throws {
        var document = try PagesReader.document(from: Self.data(file))
        let edits = ["alt": "Lighthouse 🌊", "link": "https://example.org/map?a=1&b=2", "rotation": "45"]
        for (key, value) in edits {
            let field = try #require(document.pictureFields.first { $0.id.hasSuffix("/" + key) })
            let changed = document.editInspectorField(field.id, value: value)
            #expect(changed)
        }
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let reopened = try PagesReader.document(from: PagesWriter.data(for: document))
        let edited = try #require(PagesWriter.pictures(reopened).values.first)
        #expect(edited.altText == edits["alt"])
        #expect(edited.rotation == 45)
        #expect(edited.clickRelationshipID.flatMap { reopened.package.addedLinks[$0] } == edits["link"])
    }

    @Test(arguments: ["Sample.pages", "FloatingObjects.pages", "Layout.pages"])
    func editPicture(_ file: String) throws {
        var document = try PagesReader.document(from: Self.data(file))
        let original = try #require(PagesWriter.pictures(document).values.first)
        for i in document.body.indices {
            guard case .paragraph(var paragraph) = document.body[i] else { continue }
            for j in paragraph.inlines.indices where paragraph.inlines[j].content == .image(original) {
                var picture = original
                picture.width = 83
                picture.height = 57
                picture.rotation = 33
                if picture.isFloating { picture.horizontalOffset = 121 }
                paragraph.inlines[j].content = .image(picture)
            }
            document.body[i] = .paragraph(paragraph)
        }
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let saved = try PagesReader.document(from: PagesWriter.data(for: document))
        let result = try #require(PagesWriter.pictures(saved).values.first)
        #expect(result.width == 83 && result.height == 57 && result.rotation == 33)
        if original.isFloating { #expect(result.horizontalOffset == 121) }
    }

    @Test func editFootnote() throws {
        var document = try PagesReader.document(from: Self.data("Sample.pages"))
        try #require(document.notes.count == 1)
        for text in ["Updated 🎵\n二行目", "", "Again"] {
            document.notes[0].text = text
            #expect(!PagesWriter.hasUnsavableChanges(document))
            let saved = try PagesReader.document(from: PagesWriter.data(for: document))
            #expect(saved.notes.map(\.text) == [text])
            #expect(saved.body.count == document.body.count)
            document = saved
        }
    }

    @Test("Reading a Pages document keeps it, with where the body's pictures, tables, notes and lists came from")
    func source() throws {
        let data = Self.data("Sample.pages")
        let document = try PagesReader.document(from: data)
        let source = try #require(document.pagesSource)
        let body = try #require(source.body)
        #expect(body.storage == 1_732_641)
        #expect(body.images.count == 1)
        #expect(body.tables.count == 1)
        #expect(body.notes.count == 1)
        #expect(!body.lists.isEmpty)
        #expect(body.original?.document.body == document.body)
        // Every file is kept, those the reader leaves unread among them.
        #expect(try source.files().keys.sorted() == PagesReader.unwrapped(ZipArchive.entries(in: data)).keys.sorted())
        // Whatever it holds, a source is the one it is.
        #expect(document.pagesSource == source)
        #expect(try PagesReader.document(from: data).pagesSource != source)
    }

    @Test func resizeMergedTable() throws {
        var document = try PagesReader.document(from: Self.data("Fields.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index] else { Issue.record("Missing table"); return }
        #expect(!TableEditing.canMerge(table, rows: 1...1, columns: 0...1))
        #expect(!TableEditing.canMerge(table, rows: 2...2, columns: 0...1))
        TableEditing.insertRow(in: &table, at: 1, below: true)
        TableEditing.insertColumn(in: &table, at: 0, after: true)
        document.body[index] = .table(table)
        try #require(!PagesWriter.hasUnsavableChanges(document))
        document = try PagesReader.document(from: PagesWriter.data(for: document))
        guard case .table(var saved) = document.body[index] else { Issue.record("Missing table"); return }
        #expect(saved.rows[0].cells.map(\.gridSpan) == [3, 1])
        #expect(saved.rows.dropFirst().map { $0.cells[0].verticalMerge } == [.restart, .continue, .continue])
        #expect(saved.rows[3].cells[3].plainText == "C3")
        TableEditing.split(in: &saved, at: .init(row: 0, column: 0))
        TableEditing.split(in: &saved, at: .init(row: 1, column: 0))
        TableEditing.setText("Fresh", row: 0, cell: 1, in: &saved)
        document.body[index] = .table(saved)
        try #require(!PagesWriter.hasUnsavableChanges(document))
        document = try PagesReader.document(from: PagesWriter.data(for: document))
        guard case .table(let split) = document.body[index] else { Issue.record("Missing table"); return }
        #expect(split.rows[0].cells.map(\.plainText) == ["Wide", "Fresh", "", "C1"])
        #expect(split.rows.map { $0.cells[0].plainText } == ["Wide", "Tall", "", ""])
        #expect(split.rows.flatMap(\.cells).allSatisfy { $0.gridSpan == 1 && $0.verticalMerge == nil })
    }

    @Test func mergeAndSplitPagesCells() throws {
        var document = try PagesReader.document(from: Self.data("Sample.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        let first = CellPosition(row: 0, column: 0)
        for operation in [TableEditing.CellFormat.mergeCells, .splitCell] {
            guard case .table(var table) = document.body[index] else { Issue.record("Missing table"); return }
            let start = operation == .mergeCells ? first : CellPosition(row: 1, column: 0)
            TableEditing.format(operation, in: &table, from: start, to: .init(row: 1, column: 1))
            document.body[index] = .table(table)
            try #require(!PagesWriter.hasUnsavableChanges(document))
            document = try PagesReader.document(from: PagesWriter.data(for: document))
            guard case .table(let saved) = document.body[index] else { Issue.record("Missing table"); return }
            #expect(saved.rows[0].cells[0].plainText == "A1\nB1\nA2\nB2")
            #expect(saved.rows[0].cells[0].gridSpan == (operation == .mergeCells ? 2 : 1))
            #expect(saved.rows[1].cells.allSatisfy { $0.plainText.isEmpty })
        }
    }

    @Test func clearAndRefillInputs() throws {
        var document = try PagesReader.document(from: Self.data("Formats.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        func save(_ inputs: [String]) throws -> Table {
            guard case .table(var table) = document.body[index] else { throw IWorkError.notAnIWorkDocument }
            for (offset, input) in inputs.enumerated() {
                TableEditing.setText(input, row: 1, cell: offset + 1, in: &table)
            }
            document.body[index] = .table(table)
            try #require(!PagesWriter.hasUnsavableChanges(document))
            document = try PagesReader.document(from: PagesWriter.data(for: document))
            guard case .table(let result) = document.body[index] else { throw IWorkError.notAnIWorkDocument }
            return result
        }
        let cleared = try save(["", "", ""])
        #expect(cleared.rows[1].cells.map(\.plainText) == ["A", "", "", "", "0"])
        #expect(cleared.rows[3].cells.map(\.plainText) == ["Total", "98765", "$99.00", "12.5%", "98864"])
        var filled = try save(["100", "$42.00", "40%"])
        #expect(filled.rows[1].cells.map(\.plainText) == ["A", "100", "$42.00", "40%", "142"])
        #expect(filled.rows[3].cells.map(\.plainText) == ["Total", "98865", "$141.00", "52.5%", "99006"])
        TableEditing.setText("", row: 1, cell: 4, in: &filled)
        document.body[index] = .table(filled)
        #expect(PagesWriter.hasUnsavableChanges(document))
    }

    @Test func moveFormulaCells() throws {
        var document = try PagesReader.document(from: Self.data("Arithmetic.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        func save(_ edit: (inout Table) -> Void) throws -> Table {
            guard case .table(var table) = document.body[index] else { throw IWorkError.notAnIWorkDocument }
            edit(&table)
            document.body[index] = .table(table)
            try #require(!PagesWriter.hasUnsavableChanges(document))
            document = try PagesReader.document(from: PagesWriter.data(for: document))
            guard case .table(let saved) = document.body[index] else { throw IWorkError.notAnIWorkDocument }
            return saved
        }
        let expanded = try save { table in
            TableEditing.insertRow(in: &table, at: 1, below: true)
            TableEditing.setText("50", row: 2, cell: 1, in: &table)
            TableEditing.insertColumn(in: &table, at: 1, after: true)
        }
        #expect(expanded.rows[4].cells[1].plainText == "100049.5")
        let edited = try save { table in
            TableEditing.setText("100", row: 1, cell: 1, in: &table)
            TableEditing.setText("75", row: 2, cell: 3, in: &table)
        }
        #expect(edited.rows[4].cells[1].plainText == "98915")
        #expect(edited.rows[4].cells[3].plainText == "$1408.50")
        #expect(edited.rows[4].cells[5].plainText == "102467.5")
        var smaller = try save { table in
            TableEditing.deleteColumn(in: &table, at: 2)
            TableEditing.deleteRow(in: &table, at: 2)
        }
        #expect(smaller.rows[3].cells[1].plainText == "98865")
        #expect(smaller.rows[3].cells[2].plainText == "$1333.50")
        TableEditing.deleteRow(in: &smaller, at: 1)
        document.body[index] = .table(smaller)
        #expect(PagesWriter.hasUnsavableChanges(document))
    }

    @Test func trimAbsoluteFormulaRange() throws {
        func reference(_ column: UInt64) -> ProtoMessage {
            var node = ProtoMessage(), x = ProtoMessage(), y = ProtoMessage()
            node.set(1, .varint(36))
            x.set(1, .varint(column * 2))
            x.set(2, .varint(1))
            y.set(1, .varint(0))
            node.set(26, message: x)
            node.set(27, message: y)
            return node
        }
        var colon = ProtoMessage()
        colon.set(1, .varint(29))
        let nodes = [reference(0), reference(3), colon]
        let moved = try #require(PagesNumbers.Formula.relocated(nodes, from: .init(row: 0, column: 4),
            to: .init(row: 1, column: 5), rows: [0: 1], columns: [1: 1, 2: 4, 4: 5]))
        #expect(moved[0].message(26)?.uint(1) == 2)
        #expect(moved[1].message(26)?.uint(1) == 8)
        #expect(moved[1].message(27)?.uint(1) == 0)
        #expect(PagesNumbers.Formula.relocated(nodes, from: .init(row: 0, column: 4),
            to: .init(row: 0, column: 0), rows: [0: 0], columns: [4: 0]) == nil)
    }

    @Test func splitMovedFormula() throws {
        var numbers = PagesNumbers(locale: Locale(identifier: "en_US"))
        var node = ProtoMessage(), column = ProtoMessage(), row = ProtoMessage()
        node.set(1, .varint(36))
        column.set(1, .varint(1))
        row.set(1, .varint(0))
        node.set(26, message: column)
        node.set(27, message: row)
        var array = ProtoMessage(), formula = ProtoMessage(), entry = ProtoMessage()
        array.set(1, message: node)
        formula.set(1, message: array)
        entry.set(2, .varint(2))
        entry.set(5, message: formula)
        numbers.definitions[1] = entry
        var budget = 100
        for c in 0...2 {
            let p = PagesNumbers.Position(row: 0, column: c)
            let ref = c == 0 ? nil : PagesNumbers.Formula([node], at: p, budget: &budget)
            numbers.cells[p] = .init(tile: 1, row: 0, offset: c * 32, value: 5, format: nil, formula: ref, formulaKey: c == 0 ? nil : 1)
        }
        let moved = try #require(numbers.relocate(rows: [0], columns: [0, nil, 1, 2], changes: [.init(row: 0, column: 0): 9], additions: [:]))
        numbers.definitions[1]?.set(2, .varint(3))
        #expect(numbers.relocate(rows: [0], columns: [0, nil, 1, 2], changes: [:], additions: [:]) == nil)
        #expect(moved.entries.count == 2)
        #expect(moved.keys.first?.0.offset == 64)
        #expect(moved.keys.first?.1 == 2)
        #expect(moved.values.count == 3)
        #expect(moved.entries[1]?.message(5)?.message(1)?.message(1)?.message(26)?.uint(1) == 3)
        #expect(moved.entries[2]?.message(5)?.message(1)?.message(1)?.message(26)?.uint(1) == 1)
    }

    @Test func unsupportedFormulaInput() throws {
        var files = try ZipArchive.entries(in: Self.data("Formats.pages"))
        let archive = try IWorkArchive(files: files)
        let store = try #require(archive.objects(ofType: 6001).first?.object.message.message(4))
        let id = try #require(store.reference(6))
        let path = try #require(archive.locations[id])
        var file = try IWorkArchiveFile(try #require(files[path]), name: path)
        var list = try #require(file.message(id))
        var entries = list.messages(3)
        let key = try #require(entries.firstIndex { $0.uint(1) == 3 })
        var formula = try #require(entries[key].message(5))
        var expression = try #require(formula.message(1))
        var nodes = expression.messages(1)
        var unknown = ProtoMessage()
        unknown.set(1, .varint(16))
        unknown.set(2, .varint(9999))
        unknown.set(3, .varint(1))
        nodes.append(unknown)
        expression.replace(1, withMessages: nodes)
        formula.set(1, message: expression)
        entries[key].set(5, message: formula)
        list.replace(3, withMessages: entries)
        file.replace(id, with: list, references: file.references(id))
        files[path] = file.data
        var document = try PagesReader.document(from: ZipArchive.archive(entries: files.map { (path: $0.key, data: $0.value) }))
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index],
              case .paragraph(var paragraph) = table.rows[1].cells[0].blocks.first else {
            Issue.record("Missing label")
            return
        }
        paragraph.inlines[0].content = .text("B")
        table.rows[1].cells[0].blocks = [.paragraph(paragraph)]
        document.body[index] = .table(table)
        #expect(PagesWriter.hasUnsavableChanges(document))
    }

    @Test func arithmeticArchive() throws {
        let input = Self.data("Arithmetic.pages")
        var document = try PagesReader.document(from: input)
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index],
              case .paragraph(var paragraph) = table.rows[1].cells[1].blocks.first else {
            Issue.record("Missing numeric cell")
            return
        }
        paragraph.inlines[0].content = .text("100")
        table.rows[1].cells[1].blocks = [.paragraph(paragraph)]
        document.body[index] = .table(table)
        try #require(!PagesWriter.hasUnsavableChanges(document))
        let saved = try PagesWriter.data(for: document)
        let reopened = try PagesReader.document(from: saved)
        guard case .table(let result) = reopened.body[index] else { Issue.record("Missing table"); return }
        #expect(result.rows[1].cells[4].plainText == "3603.5")
        #expect(result.rows[3].cells[4].plainText == "102467.5")
        func formulas(_ file: Data) throws -> [UInt8] {
            let archive = try IWorkArchive(files: ZipArchive.entries(in: file))
            let store = try #require(archive.objects(ofType: 6001).first?.object.message.message(4))
            return try #require(archive[store.reference(6)]?.message.encoded)
        }
        #expect(try formulas(input) == formulas(saved))
    }

    @Test func formulaOperators() {
        func node(_ kind: UInt64) -> ProtoMessage {
            var item = ProtoMessage()
            item.set(1, .varint(kind))
            return item
        }
        func number(_ value: Double) -> ProtoMessage {
            var item = node(17)
            item.set(4, .fixed64(value.bitPattern))
            return item
        }
        func function(_ kind: UInt64, _ count: UInt64 = 1) -> ProtoMessage {
            var item = node(16)
            item.set(2, .varint(kind))
            item.set(3, .varint(count))
            return item
        }
        func evaluate(_ nodes: [ProtoMessage], limit: Int = 100) -> Decimal? {
            var budget = limit
            let formula = PagesNumbers.Formula(nodes, at: .init(row: 2, column: 2), budget: &budget)
            return formula?.value { Decimal($0.row * 2 + $0.column + 1) }
        }
        var span = ProtoMessage()
        span.set(1, .varint(UInt64(bitPattern: -2)))
        span.set(2, .varint(UInt64(bitPattern: -1)))
        var rectangle = ProtoMessage()
        rectangle.set(1, message: span)
        rectangle.set(2, message: span)
        var range = node(67)
        range.set(40, message: rectangle)
        for (kind, expected) in [(15, 2.5), (30, 4), (84, 4), (86, 2.5), (88, 1), (113, 24), (168, 10)] {
            #expect(evaluate([range, function(UInt64(kind))]) == Decimal(expected))
        }
        #expect(evaluate([range, function(168)], limit: 3) == nil)
        #expect(evaluate([range, function(23)]) == 2)
        #expect(evaluate([range, function(130)]) == 2)
        #expect(evaluate([range, number(2), number(1), function(63, 3)]) == 3)
        #expect(evaluate([range, number(1), number(3), function(63, 3)]) == nil)
        #expect(evaluate([number(2), number(10), number(20), function(19, 3)]) == 20)
        #expect(evaluate([number(2), range, number(2), number(0), function(59, 4)]) == 4)
        #expect(evaluate([number(3), range, number(2), number(0), function(165, 4)]) == 4)
        #expect(evaluate([number(2), range, number(2), number(0), function(165, 4)]) == nil)
        #expect(evaluate([number(2), range, number(2), function(165, 3)]) == 2)
        #expect(evaluate([number(1), range, number(-1), function(59, 3)]) == nil)
        #expect(evaluate([range, function(147)]) == 30)
        #expect(evaluate([range, number(2), function(74, 2)]) == 3)
        #expect(evaluate([range, number(2), function(138, 2)]) == 2)
        #expect(evaluate([range, number(5), function(138, 2)]) == nil)
        #expect(evaluate([number(-2.7), function(65)]) == -3)
        #expect(evaluate([number(-2.7), function(157)]) == -2)
        #expect(evaluate([number(-2.7), function(133)]) == -1)
        #expect(evaluate([number(-7), number(2), function(92, 2)]) == 1)
        #expect(evaluate([number(7), number(0), function(92, 2)]) == nil)
        #expect(evaluate([number(-1.25), number(1), function(127, 2)]) == Decimal(string: "-1.2"))
        #expect(evaluate([number(-1.25), number(1), function(128, 2)]) == Decimal(string: "-1.3"))
        #expect(evaluate([number(82), number(-1), function(128, 2)]) == 90)
        let comparison = [number(3), number(2), node(7)]
        let yes = [node(34), number(9), node(35)]
        let invalid = [node(34), number(1), number(0), node(4), node(35)]
        let choose = function(62, 3)
        #expect(evaluate(comparison + yes + invalid + [choose]) == 9)
        #expect(evaluate(comparison + invalid + yes + [choose]) == nil)
        #expect(evaluate(comparison + [function(96)] + invalid + yes + [choose]) == 9)
        #expect(evaluate(comparison + comparison + [function(7, 2), number(3), number(4), choose]) == 3)
        #expect(evaluate(comparison + [node(34), number(3)]) == nil)
        #expect(evaluate([number(9), node(35)]) == nil)
        var body = ProtoMessage()
        body.replace(1, withMessages: comparison + yes + invalid + [choose])
        var branch = node(26)
        branch.set(14, message: body)
        var flag = node(18)
        flag.set(5, .varint(0))
        #expect(evaluate([flag, flag, function(102, 2), number(0), branch, choose]) == 9)
        #expect(evaluate([flag, number(2), branch, choose, number(2), node(3)]) == 18)
        #expect(evaluate(Array(repeating: node(34), count: 14) + [number(1)]) == nil)
        #expect(evaluate([number(2), number(3), node(5), number(4), node(4)]) == 2)
        #expect(evaluate([number(25), node(15), node(13), function(1)]) == Decimal(0.25))
        #expect(evaluate([number(1.75), number(1), function(126, 2)]) == Decimal(string: "1.8"))
        #expect(evaluate([number(1), number(0), node(4)]) == nil)
        #expect(evaluate([number(1), number(2)]) == nil)
        #expect(evaluate([node(1)]) == nil)
        #expect(evaluate([function(168)]) == nil)
        #expect(evaluate([range, function(999)]) == nil)
        #expect(evaluate([node(36)]) == nil)
    }

    @Test func formulaCriteria() {
        typealias Position = PagesNumbers.Position
        func node(_ kind: UInt64) -> ProtoMessage {
            var item = ProtoMessage()
            item.set(1, .varint(kind))
            return item
        }
        func range(_ column: Int, _ rows: Int = 3) -> ProtoMessage {
            var cols = ProtoMessage(), span = ProtoMessage(), rectangle = ProtoMessage()
            cols.set(1, .varint(UInt64(column)))
            span.set(1, .varint(0))
            span.set(2, .varint(UInt64(rows - 1)))
            rectangle.set(3, message: cols)
            rectangle.set(4, message: span)
            var item = node(67)
            item.set(40, message: rectangle)
            return item
        }
        func criterion(_ text: String) -> ProtoMessage {
            var item = node(19)
            item.set(6, .bytes(Array(text.utf8)[...]))
            return item
        }
        let tags = [Position(row: 0, column: 0): "North", Position(row: 1, column: 0): "East", Position(row: 2, column: 0): "N*"]
        func evaluate(_ kind: UInt64, _ args: [ProtoMessage]) -> Decimal? {
            var call = node(16), budget = 100
            call.set(2, .varint(kind))
            call.set(3, .varint(UInt64(args.count)))
            let formula = PagesNumbers.Formula(args + [call], at: .init(row: 0, column: 0), budget: &budget)
            return formula?.value(text: tags) { Decimal(($0.row + 1) * $0.column) }
        }
        func number(_ n: Double) -> ProtoMessage {
            var item = node(17)
            item.set(4, .fixed64(n.bitPattern))
            return item
        }
        let names = range(0), values = range(1), weights = range(2)
        #expect(evaluate(83, [criterion("n*"), names, number(0)]) == 1)
        #expect(evaluate(83, [criterion("N~*"), names, number(0)]) == 3)
        #expect(evaluate(83, [number(1.5), values, number(-1)]) == 2)
        #expect(evaluate(81, [number(2.5), values, weights]) == 4)
        #expect(evaluate(314, [criterion("east"), names, weights]) == 4)
        #expect(evaluate(314, [criterion("West"), names, weights, number(42)]) == 42)
        #expect(evaluate(314, [criterion("West"), names, range(1, 2), number(42)]) == nil)
        #expect(evaluate(315, [criterion("n*"), names]) == 3)
        #expect(evaluate(315, [criterion("n*"), names, number(2), number(-1)]) == 3)
        #expect(evaluate(315, [number(2.5), values, number(-1)]) == 2)
        #expect(evaluate(315, [number(2.5), values, number(1)]) == 3)
        #expect(evaluate(33, [names, criterion("n*")]) == 2)
        #expect(evaluate(33, [names, criterion("N~*")]) == 1)
        #expect(evaluate(33, [names, criterion("<>east")]) == 2)
        #expect(evaluate(145, [names, criterion("E?st"), values]) == 2)
        #expect(evaluate(145, [values, criterion(">=2"), weights]) == 10)
        #expect(evaluate(145, [names, criterion("East"), range(1, 2)]) == nil)
        #expect(evaluate(234, [values, criterion(">1")]) == Decimal(string: "2.5"))
        #expect(evaluate(234, [values, criterion(">4")]) == nil)
        #expect(evaluate(231, [weights, names, criterion("N*"), values, criterion(">1")]) == 6)
        #expect(evaluate(232, [weights, names, criterion("N*")]) == 4)
        #expect(evaluate(233, [names, criterion("N*"), values, criterion("<=2")]) == 1)
        #expect(evaluate(309, [weights, names, criterion("N*")]) == 6)
        #expect(evaluate(310, [weights, names, criterion("N*")]) == 2)
        #expect(evaluate(146, [values, weights]) == 28)
        #expect(evaluate(146, [values, range(2, 2)]) == nil)
        #expect(evaluate(233, [values, criterion(">=1"), weights]) == nil)
    }

    @Test func formulaCycleAndStaleCache() throws {
        var numbers = PagesNumbers(locale: Locale(identifier: "en_US"))
        let origin = PagesNumbers.Position(row: 0, column: 0)
        let target = PagesNumbers.Position(row: 0, column: 1)
        var offset = ProtoMessage()
        offset.set(1, .varint(0))
        var ref = ProtoMessage()
        ref.set(1, .varint(36))
        ref.set(26, message: offset)
        ref.set(27, message: offset)
        var budget = 20
        var count = ProtoMessage()
        count.set(1, .varint(16))
        count.set(2, .varint(30))
        count.set(3, .varint(1))
        let counter = try #require(PagesNumbers.Formula([ref, count], at: origin, budget: &budget))
        #expect(counter.value(text: [origin: ""], blanks: [origin: .init(kind: .automatic)]) { _ in nil } == 0)
        let selfReference = try #require(PagesNumbers.Formula([ref], at: origin, budget: &budget))
        numbers.cells[origin] = .init(tile: 1, row: 0, offset: 0, value: 2, format: nil, formula: selfReference)
        #expect(numbers.updates([:]) == nil)
        numbers.cells[origin]?.formula = nil
        numbers.cells[target] = .init(tile: 1, row: 0, offset: 40, value: 3, format: nil, formula: selfReference)
        #expect(numbers.updates([origin: 4]) == nil)
    }

    @Test func formulaReferenceLimit() throws {
        let archive = try IWorkArchive(files: ZipArchive.entries(in: Self.data("Formats.pages")))
        let store = try #require(archive.objects(ofType: 6001).first?.1.message.message(4))
        let entries = try #require(archive[store.reference(6)]?.message.messages(3))
        let formulas = Dictionary(uniqueKeysWithValues: entries.map { ($0.uint(1), $0) })
        let tile = try #require(store.message(3)?.messages(1).first?.reference(2))
        let row = try #require(archive[tile]?.message.messages(5).dropFirst().first)
        let offsets = Array(try #require(row.bytes(7)))
        let buffer = try #require(row.bytes(6))
        let offset = Int(offsets[8]) | Int(offsets[9]) << 8
        for limit in [1, 2] {
            var numbers = PagesNumbers(locale: Locale(identifier: "en_US"), remainingReferences: limit)
            numbers.record(UUID(), at: .init(row: 1, column: 4), tile: tile, row: 1, offset: offset,
                           bytes: buffer.dropFirst(offset), format: nil, formulas: formulas)
            #expect(numbers.supported == (limit == 2))
            #expect(numbers.cells.count == (limit == 2 ? 1 : 0))
        }
    }

    @Test func groupedLayoutTable() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Web/engine/tests/GroupedTable.pages")
        var document = try PagesReader.document(from: Data(contentsOf: url))
        #expect(document.unsupportedFeatures.isEmpty)
        guard case .table(var table) = document.body.dropFirst().first,
              case .paragraph(var input) = table.rows[1].cells[1].blocks.first else {
            Issue.record("Missing table in nested group")
            return
        }
        input.inlines[0].content = .text("100")
        table.rows[1].cells[1].blocks = [.paragraph(input)]
        document.body[1] = .table(table)
        let native = try PagesReader.document(from: PagesWriter.data(for: document))
        let copy = try DOCXReader.document(from: DOCXWriter.data(from: native))
        for saved in [native, copy] {
            guard case .table(let result) = saved.body.dropFirst().first else {
                Issue.record("Missing saved table")
                return
            }
            #expect(result.position?.x == 124)
            #expect(result.position?.y == 209)
            #expect(result.rows[3].cells[4].plainText == "100198.5")
        }
    }

    @Test func numericCells() throws {
        var document = try PagesReader.document(from: Self.data("Formats.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        guard case .table(var table) = document.body[index] else { Issue.record("Missing table"); return }
        func set(_ row: Int, _ column: Int, _ text: String) {
            guard case .paragraph(var paragraph) = table.rows[row].cells[column].blocks.first else { return }
            paragraph.inlines[0].content = .text(text)
            table.rows[row].cells[column].blocks = [.paragraph(paragraph)]
            document.body[index] = .table(table)
        }
        set(1, 1, "-10.5")
        set(2, 2, "$11.00")
        set(1, 3, "50%")
        try #require(!PagesWriter.hasUnsavableChanges(document))
        let saved = try PagesReader.document(from: PagesWriter.data(for: document))
        guard case .table(let result) = saved.body[index] else { Issue.record("Missing saved table"); return }
        #expect(result.rows.dropFirst().map { $0.cells.map(\.plainText) } == [
            ["A", "-10.5", "$1234.50", "50%", "1224"],
            ["B", "98765", "$11.00", "12.5%", "98776"],
            ["Total", "98754.5", "$1245.50", "62.5%", "100000"],
        ])
        set(1, 4, "99")
        #expect(PagesWriter.hasUnsavableChanges(document))
        set(1, 4, "2469")
        set(1, 1, "7oops")
        #expect(PagesWriter.hasUnsavableChanges(document))
    }

    @Test func sharedStrings() throws {
        var document = try PagesReader.document(from: Self.data("SharedCells.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        var expected = ["Shared", "Shared"]
        for (column, text) in [(1, "日本 🎼"), (0, "Other"), (1, "")] {
            guard case .table(var table) = document.body[index],
                  case .paragraph(var paragraph) = table.rows[0].cells[column].blocks.first else {
                Issue.record("Missing shared string cell")
                return
            }
            #expect(table.rows[0].cells.map(\.plainText) == expected)
            expected[column] = text
            paragraph.inlines[0].content = .text(text)
            table.rows[0].cells[column].blocks = [.paragraph(paragraph)]
            document.body[index] = .table(table)
            try #require(!PagesWriter.hasUnsavableChanges(document))
            let data = try PagesWriter.data(for: document)
            document = try PagesReader.document(from: data)
            guard case .table(let saved) = document.body[index] else { Issue.record("Missing table"); return }
            #expect(saved.rows[0].cells.map(\.plainText) == expected)
            let archive = try IWorkArchive(files: ZipArchive.entries(in: data))
            let store = try #require(archive.objects(ofType: 6001).first?.1.message.message(4))
            let strings = try #require(archive[store.reference(4)]?.message.messages(3))
            #expect(strings.map { $0.uint(2) } == [1, 1])
            let tile = try #require(store.message(3)?.messages(1).first?.reference(2))
            let row = try #require(archive[tile]?.message.messages(5).first)
            for field in [3, 6] {
                let buffer = Array(try #require(row.bytes(field)))
                #expect(buffer[12] == 1 && buffer[28] == 2)
            }
        }
    }

    @Test func shapeTextOffsets() throws {
        func shape(_ text: String) -> ShapeSpec {
            ShapeSpec(text: text + "\nB", paragraphs: [
                ShapeParagraph(runs: [ShapeRun(text: text)]), ShapeParagraph(runs: [ShapeRun(text: "B")])
            ])
        }
        var storage = ProtoMessage()
        storage.set(3, .bytes(Array("A\u{2029}B".utf8)[...]))
        var style = ProtoMessage()
        style.set(1, .varint(2))
        style.set(2, message: .reference(77))
        var table = ProtoMessage()
        table.set(1, message: style)
        storage.set(5, message: table)
        let saved = try PagesTextBoxes.writing(shape("曲🎼"), over: shape("A"), storage: storage)
        #expect(saved.strings(3) == ["曲🎼\u{2029}B"])
        #expect(saved.message(5)?.message(1)?.uint(1) == 4)
        #expect(saved.message(5)?.message(1)?.reference(2) == 77)
        style.set(1, .varint(1))
        table.set(1, message: style)
        storage.set(5, message: table)
        storage.set(3, .bytes(Array("AB\u{2029}B".utf8)[...]))
        #expect(!PagesTextBoxes.supports(storage, shape: shape("AB")))
    }

    @Test func sharedShapeStorage() throws {
        var document = try PagesReader.document(from: Self.data("TwoPages.pages"))
        let field = try #require(document.textBoxFields.first)
        document.body.append(document.body[0])
        let edited = document.editInspectorField(field.id, value: "Ambiguous")
        #expect(!edited)
        #expect(PagesWriter.hasUnsavableChanges(document))
    }

    @Test func layoutWithoutBodyStorage() throws {
        var files = try ZipArchive.entries(in: Self.data("TwoPages.pages"))
        let archive = try IWorkArchive(files: files)
        let root = try #require(archive.objects(ofType: PagesReader.Types.document).first)
        let path = try #require(archive.locations[root.identifier])
        var file = try IWorkArchiveFile(files[path]!, name: path)
        var message = root.object.message
        let refs = file.references(root.identifier).filter { $0 != message.reference(4) }
        message.remove(4)
        file.replace(root.identifier, with: message, references: refs)
        files[path] = file.data
        var document = try PagesReader.document(fromFiles: files)
        let body = try #require(document.pagesSource?.body)
        #expect(body.isPageLayout && body.storage == nil)
        #expect(try PagesWriter.files(for: document) == files)
        let box = try #require(document.textBoxFields.last)
        let changed = document.editInspectorField(box.id, value: "Revised heading")
        try #require(changed)
        let saved = try PagesWriter.data(for: document)
        let after = try IWorkArchive(files: ZipArchive.entries(in: saved))
        #expect(after[root.identifier]?.message.has(4) == false)
        let reopened = try PagesReader.document(from: saved)
        #expect(reopened.textBoxFields.last?.value == "Revised heading")
        document.body.append(.paragraph(Paragraph()))
        #expect(PagesWriter.hasUnsavableChanges(document))
        #expect(throws: CocoaError.self) { try PagesWriter.data(for: document) }

        message.set(4, message: .reference(UInt64.max))
        file.replace(root.identifier, with: message, references: refs)
        files[path] = file.data
        let broken = try PagesReader.document(fromFiles: files)
        #expect(broken.pagesSource?.body == nil)
    }

    @Test func legacyPackage() throws {
        let document = try PagesReader.document(from: Self.data("Formats09.pages"))
        #expect(document.pagesSource != nil)
        #expect(document.pagesSource?.body == nil)
    }

    @Test(arguments: ["TwoPages.pages", "Layout.pages", "FloatingObjects.pages"])
    func editPlacedText(_ name: String) throws {
        var document = try PagesReader.document(from: Self.data(name))
        let fields = document.textBoxFields
        let last = try #require(fields.last)
        let storage = try #require(document.pagesSource?.body?.storage)
        let before = try IWorkArchive(files: ZipArchive.entries(in: Self.data(name)))
        let invalid = document.editInspectorField(last.id, value: "new\nparagraph")
        #expect(!invalid)
        let edited = document.editInspectorField(last.id, value: "第２章 🎼")
        #expect(edited)
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let data = try PagesWriter.data(for: document)
        let after = try IWorkArchive(files: ZipArchive.entries(in: data))
        if document.pagesSource?.body?.isPageLayout == true {
            #expect(before[storage]?.message.encoded == after[storage]?.message.encoded)
        }
        let reopened = try PagesReader.document(from: data)
        #expect(reopened.textBoxFields.map(\.value) == fields.dropLast().map(\.value) + ["第２章 🎼"])
        #expect(reopened.textBoxFields.map(\.id) == fields.map(\.id))
    }
}

/// Saves edits back into Pages documents, and reads them again.
@Suite("Pages saving")
struct PagesSavingTests {
    /// Word processing documents, and last, a page layout one.
    static let fixtures = ["Sample.pages", "Fields.pages", "Formats.pages", "TwoPages.pages"]

    /// Where documents are written for checking in Pages itself, when the folder exists.
    static let checks = URL(fileURLWithPath: "/tmp/pagescheck/written")

    static func saved(_ document: WordDocument, as name: String? = nil) throws -> WordDocument {
        let data = try PagesWriter.data(for: document)
        if let name, FileManager.default.fileExists(atPath: checks.path) {
            try data.write(to: checks.appending(path: name))
        }
        return try PagesReader.document(from: data)
    }

    static func paragraphs(_ document: WordDocument) -> [Paragraph] {
        document.body.compactMap { if case .paragraph(let paragraph) = $0 { paragraph } else { nil } }
    }

    /// The document with the first paragraph that starts with a prefix changed.
    static func editing(
        _ document: WordDocument, startingWith prefix: String, _ edit: (inout Paragraph) -> Void
    ) -> WordDocument {
        var document = document
        let index = document.body.firstIndex {
            if case .paragraph(let paragraph) = $0 { paragraph.plainText.hasPrefix(prefix) } else { false }
        }!
        guard case .paragraph(var paragraph) = document.body[index] else { return document }
        edit(&paragraph)
        document.body[index] = .paragraph(paragraph)
        return document
    }

    @Test("A document saved unedited is the file it was", arguments: fixtures)
    func unedited(name: String) throws {
        let document = try PagesReader.document(from: PagesWriterTests.data(name))
        let files = try document.pagesSource!.files()
        #expect(try PagesWriter.files(for: document) == files)
        _ = try Self.saved(document, as: "Unedited-" + name)
    }

    @Test("Every document takes text typed at its start and a paragraph taken from its end", arguments: fixtures.dropLast())
    func edits(name: String) throws {
        var document = try PagesReader.document(from: PagesWriterTests.data(name))
        let before = Self.paragraphs(document).map(\.plainText)
        let first = document.body.firstIndex { if case .paragraph = $0 { true } else { false } }!
        guard case .paragraph(var paragraph) = document.body[first] else { return }
        paragraph.inlines.insert(Inline(.text("Edited. "), format: paragraph.inlines.first?.format ?? RunFormat()), at: 0)
        document.body[first] = .paragraph(paragraph)
        let last = document.body.lastIndex { if case .paragraph(let p) = $0 { !p.plainText.isEmpty } else { false } }!
        let removed = Self.paragraphs(document).filter { !$0.plainText.isEmpty }.last!.plainText
        document.body.remove(at: last)
        let saved = try Self.saved(document, as: "Edited-" + name)
        var expected = before
        expected[0] = "Edited. " + expected[0]
        expected.remove(at: expected.lastIndex(of: removed)!)
        #expect(Self.paragraphs(saved).map(\.plainText).filter { !$0.isEmpty } == expected.filter { !$0.isEmpty })
    }

    @Test("Text typed into a paragraph is saved, and the rest keeps its formatting")
    func typing() throws {
        let document = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        let edited = Self.editing(document, startingWith: "This is a bold word") { paragraph in
            guard case .text(let text) = paragraph.inlines[0].content else { return }
            paragraph.inlines[0].content = .text("Typed. " + text)
        }
        let saved = try Self.saved(edited, as: "Typing.pages")
        let before = Self.paragraphs(document)
        let after = Self.paragraphs(saved)
        #expect(after.map(\.plainText) == before.map(\.plainText).map {
            $0.hasPrefix("This is a bold word") ? "Typed. " + $0 : $0
        })
        for (old, new) in zip(before, after) {
            #expect(old.properties == new.properties, "\(old.plainText)")
            #expect(old.inlines.map(\.format) == new.inlines.map(\.format) || old.plainText.hasPrefix("This"), "\(old.plainText)")
        }
        // The bold word is still bold, after the typing.
        let bold = after[1].inlines.first { if case .text(let text) = $0.content { text == "bold" } else { false } }
        #expect(bold?.format.style.isBold == true)
        // The picture, table and footnote are still there.
        #expect(saved.body.contains { if case .table = $0 { true } else { false } })
        #expect(after.contains { $0.inlines.contains { if case .image = $0.content { true } else { false } } })
        #expect(saved.notes.map(\.text) == document.notes.map(\.text))
    }

    @Test("Formatting made in Libretto is saved as a style Pages has, or one made for it")
    func formatting() throws {
        let document = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        var edited = Self.editing(document, startingWith: "Final paragraph") { paragraph in
            guard case .text(let text) = paragraph.inlines[0].content else { return }
            var bold = paragraph.inlines[0]
            bold.content = .text("Final")
            bold.format.style.isBold = true
            var red = paragraph.inlines[0]
            red.content = .text(String(text.dropFirst(5)))
            red.format.style.colorHex = "FF0000"
            red.format.style.isItalic = true
            paragraph.inlines = [bold, red]
            paragraph.properties.alignment = .center
        }
        edited = Self.editing(edited, startingWith: "Second page paragraph") { paragraph in
            paragraph.properties.styleID = ParagraphStyleChoice.heading1.defaultID
            paragraph.properties.outlineLevel = 0
        }
        let saved = try Self.saved(edited, as: "Formatting.pages")
        let final = Self.paragraphs(saved).first { $0.plainText.hasPrefix("Final") }!
        #expect(final.plainText == "Final paragraph.")
        #expect(final.properties.alignment == .center)
        #expect(final.inlines.first?.format.style.isBold == true)
        #expect(final.inlines.last?.format.style.colorHex == "FF0000")
        #expect(final.inlines.last?.format.style.isItalic == true)
        #expect(final.inlines.last?.format.style.isBold == nil)
        let heading = Self.paragraphs(saved).first { $0.plainText.hasPrefix("Second page") }!
        #expect(heading.properties.styleID == ParagraphStyleChoice.heading1.defaultID)
        // What was not changed is as it was.
        let quarterly = Self.paragraphs(saved).first { $0.plainText.hasPrefix("Quarterly") }!
        #expect(quarterly.properties == Self.paragraphs(document).first!.properties)
        // Saving again makes no more styles.
        let again = try PagesWriter.files(for: saved)
        #expect(again == (try saved.pagesSource!.files()))
    }

    @Test("Paragraphs added, split and taken away are saved, with their lists")
    func paragraphs() throws {
        let document = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        var edited = document
        // A new bullet after the second, as pressing Return at its end makes.
        let second = edited.body.firstIndex { if case .paragraph(let p) = $0 { p.plainText == "Second bullet" } else { false } }!
        guard case .paragraph(let bullet) = edited.body[second] else { return }
        var added = bullet.splitCopy()
        added.inlines = [Inline(.text("Third bullet"), format: bullet.inlines[0].format)]
        edited.body.insert(.paragraph(added), at: second + 1)
        // The right-aligned paragraph taken away.
        edited.body.removeAll { if case .paragraph(let p) = $0 { p.plainText.hasPrefix("Right aligned") } else { false } }
        let saved = try Self.saved(edited, as: "Paragraphs.pages")
        let texts = Self.paragraphs(saved).map(\.plainText)
        #expect(texts.contains("Third bullet"))
        #expect(!texts.contains { $0.hasPrefix("Right aligned") })
        let third = Self.paragraphs(saved).first { $0.plainText == "Third bullet" }!
        let original = Self.paragraphs(saved).first { $0.plainText == "Second bullet" }!
        #expect(third.properties.list?.numberingID == original.properties.list?.numberingID)
        #expect(third.properties.list?.level == 0)
        #expect(Self.paragraphs(saved).first { $0.plainText == "Nested bullet" }?.properties.list?.level == 1)
    }

    @Test("Pages threads keep their ranges, authors and dates and remove deleted records")
    func nativeComments() throws {
        let input = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        var document = Self.editing(input, startingWith: "Quarterly Report") { paragraph in
            paragraph.inlines = [Inline(.text("🎼 ")), CommentAnchors.start("0"), Inline(.text("Viola"))]
                + CommentAnchors.end("0", referenceStyleID: nil) + [Inline(.text(" solo"))]
        }
        let date = "2026-12-21T01:02:03Z"
        document.comments = [
            Comment(id: "0", author: "Ada", date: date, text: "Review", paraID: "00000001"),
            Comment(id: "1", author: "Bo", text: "Done", paraID: "00000002", parentParaID: "00000001")
        ]
        try #require(!PagesWriter.hasUnsavableChanges(document))
        let first = try PagesWriter.files(for: document)
        let archive = try IWorkArchive(files: first)
        let storage = try #require(document.pagesSource?.body?.storage)
        let entries = try #require(archive[storage]?.message.message(23)).messages(1)
        #expect(entries.map { $0.uint(1) } == [0, 3, 8])
        let highlight = try #require(entries[1].reference(2))
        let root = try #require(archive[highlight]?.message.reference(1))
        let reply = try #require(archive[root]?.message.messages(4).first?.optionalUInt(1))
        let authors = try #require(archive.objects(ofType: 213).first?.object.message)
        let ids = authors.messages(1).compactMap { $0.optionalUInt(1) }
        for id in [root, reply] {
            let author = try #require(archive[id]?.message.reference(3))
            #expect(ids.contains(author))
            #expect(archive[id]?.message.message(5)?.has(2) == true)
        }
        document = try PagesReader.document(fromFiles: first)
        #expect(document.comments.map(\.author) == ["Ada", "Bo"])
        #expect(document.comments.first?.date == date)
        document.comments[0].isDone = true
        #expect(PagesWriter.hasUnsavableChanges(document))
        document.comments = []
        let deleted = try PagesWriter.files(for: document)
        let after = try IWorkArchive(files: deleted)
        for id in [highlight, root, reply] { #expect(after[id] == nil) }
        #expect(try PagesReader.document(fromFiles: deleted).comments.isEmpty)
    }

    @Test("Native bookmarks follow UTF-16 edits and retain identity on rename")
    func nativeBookmarks() throws {
        let input = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        var document = Self.editing(input, startingWith: "Quarterly Report") { paragraph in
            paragraph.inlines = [
                Inline(.text("🎼 ")), BookmarkAnchors.start(id: "0", name: "Range"), Inline(.text("Viola")),
                BookmarkAnchors.end(id: "0"), Inline(.text(" ")), BookmarkAnchors.start(id: "1", name: "Point"),
                BookmarkAnchors.end(id: "1"), Inline(.text("solo"))
            ]
        }
        try #require(!PagesWriter.hasUnsavableChanges(document))
        let first = try PagesWriter.files(for: document)
        let archive = try IWorkArchive(files: first)
        let storage = try #require(document.pagesSource?.body?.storage)
        let entries = try #require(archive[storage]?.message.message(15)).messages(1)
        #expect(entries.map { $0.uint(1) } == [0, 3, 8, 9])
        let ids = entries.compactMap { $0.reference(2) }
        try #require(ids.count == 2)
        #expect(ids.compactMap { archive[$0]?.message.uint(3) } == [1, 0])
        let path = try #require(archive.locations[storage])
        let file = try IWorkArchiveFile(try #require(first[path]), name: path)
        #expect(Set(ids).isSubset(of: file.references(storage)))
        document = try PagesReader.document(fromFiles: first)
        #expect(Fields.bookmarkTexts(in: document.body)["Range"] == "Viola")
        #expect(Fields.bookmarkTexts(in: document.body)["Point"] == "")
        let didRename = document.changeBookmark("Range", to: "Section")
        try #require(didRename)
        let renamed = try IWorkArchive(files: PagesWriter.files(for: document))
        #expect(renamed[ids[0]]?.message.string(2) == "Section")
        #expect(renamed[ids[0]]?.message.message(1)?.string(1) == archive[ids[0]]?.message.message(1)?.string(1))
        document = try Self.saved(document)
        let didDelete = document.changeBookmark("Point", to: nil)
        try #require(didDelete)
        document = Self.editing(document, startingWith: "🎼 ") { paragraph in
            paragraph.inlines.insert(Inline(.text("Before ")), at: 0)
        }
        let moved = try IWorkArchive(files: PagesWriter.files(for: document))
        #expect(moved[ids[1]] == nil)
        #expect(moved[storage]?.message.message(15)?.messages(1).map { $0.uint(1) } == [0, 10, 15])
        let nested = Self.editing(document, startingWith: "Before ") { paragraph in
            paragraph.inlines.insert(BookmarkAnchors.start(id: "9", name: "Nested"), at: 0)
            paragraph.inlines.append(BookmarkAnchors.end(id: "9"))
        }
        #expect(PagesWriter.hasUnsavableChanges(nested))
    }

    @Test("Pages adds a native link across separate text ranges and retires it after the last use")
    func newLink() throws {
        var document = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        let target = "https://example.org/score?a=1&b=2"
        let id = document.package.unusedRelationshipID()
        document.package.addedLinks[id] = target
        let link = Hyperlink(relationshipID: id, url: URL(string: target), attributesXML: " r:id=\"\(id)\"")
        document = Self.editing(document, startingWith: "Quarterly Report") { paragraph in
            paragraph.inlines = [Inline(.text("🎼 ")), Inline(.text("One"), hyperlink: link),
                                 Inline(.text(" and ")), Inline(.text("Two"), hyperlink: link)]
        }
        try #require(!PagesWriter.hasUnsavableChanges(document))
        let files = try PagesWriter.files(for: document)
        let archive = try IWorkArchive(files: files)
        let fields = archive.objects(ofType: PagesReader.Types.hyperlink)
        try #require(fields.count == 1)
        let field = fields[0]
        #expect(field.object.message.string(2) == target)
        #expect(field.object.message.message(1)?.string(1).flatMap(UUID.init(uuidString:)) != nil)
        let storage = try #require(document.pagesSource?.body?.storage)
        let path = try #require(archive.locations[storage])
        let file = try IWorkArchiveFile(try #require(files[path]), name: path)
        #expect(file.references(storage).contains(field.identifier))
        let metadata = try #require(archive.objects(ofType: 11006).first)
        #expect(metadata.object.message.uint(1) >= field.identifier)
        for remaining in [1, 0] {
            document = try Self.saved(document)
            document = Self.editing(document, startingWith: "🎼 One") { paragraph in
                let linked = paragraph.inlines.indices.filter { paragraph.inlines[$0].hyperlink != nil }
                #expect(linked.count == remaining + 1)
                if let index = linked.first { paragraph.inlines[index].hyperlink = nil }
            }
            let after = try IWorkArchive(files: PagesWriter.files(for: document))
            #expect(after.objects(ofType: PagesReader.Types.hyperlink).count == remaining)
        }
    }

    @Test("A link stays a link, and one taken away is gone")
    func links() throws {
        let document = try PagesReader.document(from: PagesWriterTests.data("Fields.pages"))
        let linked = Self.paragraphs(document).first { $0.inlines.contains { $0.hyperlink != nil } }!
        let kept = try Self.saved(Self.editing(document, startingWith: linked.plainText) { paragraph in
            paragraph.inlines.insert(Inline(.text("Before. ")), at: 0)
        })
        let keptParagraph = Self.paragraphs(kept).first { $0.plainText.hasPrefix("Before. ") }!
        #expect(keptParagraph.inlines.filter { $0.hyperlink != nil }.map(\.plainText)
            == linked.inlines.filter { $0.hyperlink != nil }.map(\.plainText))
        let unlinked = try Self.saved(Self.editing(document, startingWith: linked.plainText) { paragraph in
            for index in paragraph.inlines.indices { paragraph.inlines[index].hyperlink = nil }
        })
        #expect(!Self.paragraphs(unlinked).contains { $0.inlines.contains { $0.hyperlink != nil } })
    }

    @Test("The page's size and margins are saved")
    func pageSetup() throws {
        var document = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        document.pageSetup.marginLeft = 2000
        document.pageSetup.marginTop = 1800
        let saved = try Self.saved(document)
        #expect(saved.pageSetup.marginLeft == 2000)
        #expect(saved.pageSetup.marginTop == 1800)
    }

    @Test(arguments: ["Layout.pages", "TwoPages.pages", "Sample.pages"])
    func nativePageDimensions(_ name: String) throws {
        var document = try PagesReader.document(from: PagesWriterTests.data(name))
        document.pageSetup.width = 14400
        document.pageSetup.height = 17280
        document.pageSetup.marginRight = 1800
        document.pageSetup.marginBottom = 1620
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let saved = try Self.saved(document)
        #expect(saved.pageSetup.width == 14400)
        #expect(saved.pageSetup.height == 17280)
        #expect(saved.pageSetup.marginRight == 1800)
        #expect(saved.pageSetup.marginBottom == 1620)
        #expect(saved.textBoxFields.map(\.value) == document.textBoxFields.map(\.value))
        document.pageSetup.gutter = 240
        #expect(PagesWriter.hasUnsavableChanges(document))
        #expect(throws: CocoaError.self) { try PagesWriter.files(for: document) }
        document.pageSetup.gutter = 0
        document.pageSetup.verticalAlignment = .center
        #expect(PagesWriter.hasUnsavableChanges(document))
    }

    @Test(arguments: fixtures)
    func pageNumberRestarts(_ name: String) throws {
        var document = try PagesReader.document(from: PagesWriterTests.data(name))
        for start: Int? in [4, 0, nil] {
            document.pageSetup.pageNumberStart = start
            document.pageSetup.marginLeft += 20
            try #require(!PagesWriter.hasUnsavableChanges(document))
            let saved = try Self.saved(document)
            #expect(saved.pageSetup.pageNumberStart == start)
            #expect(saved.pageSetup.marginLeft == document.pageSetup.marginLeft)
            document = saved
        }
        document.pageSetup.pageNumberStart = -1
        #expect(PagesWriter.hasUnsavableChanges(document))
    }

    @Test func independentSectionRestarts() throws {
        let sample = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        let source = try #require(sample.pagesSource)
        var files = try source.files()
        let archive = try IWorkArchive(files: files)
        let id = try #require(source.body?.storage)
        let path = try #require(archive.locations[id])
        var file = try IWorkArchiveFile(#require(files[path]), name: path)
        var storage = try #require(archive[id]?.message)
        var text = Array(storage.strings(3).joined().utf16)
        let split = try #require(text.firstIndex(of: 10))
        text[split] = 4
        storage.set(3, .bytes(Array(String(decoding: text, as: UTF16.self).utf8)[...]))
        var sections = try #require(storage.message(17))
        var next = try #require(sections.messages(1).first)
        let first = try #require(next.reference(2))
        let second: UInt64 = 9_999_991
        next.set(1, .varint(UInt64(split + 1)))
        next.set(2, message: .reference(second))
        sections.replace(1, withMessages: sections.messages(1) + [next])
        storage.set(17, message: sections)
        file.replace(id, with: storage, references: file.references(id) + [second])
        file.append(second, type: UInt64(PagesReader.Types.section), version: [1],
                    message: try #require(archive[first]?.message), references: file.references(first))
        files[path] = file.data
        var document = try PagesReader.document(fromFiles: files)
        let index = try #require(document.body.firstIndex {
            if case .paragraph(let paragraph) = $0 { return paragraph.section != nil }
            return false
        })
        guard case .paragraph(var paragraph) = document.body[index] else { return }
        paragraph.section?.pageNumberStart = 8
        document.body[index] = .paragraph(paragraph)
        document.pageSetup.pageNumberStart = 2
        try #require(!PagesWriter.hasUnsavableChanges(document))
        document = try Self.saved(document)
        #expect(Self.paragraphs(document).compactMap { $0.section?.pageNumberStart } == [8])
        #expect(document.pageSetup.pageNumberStart == 2)
        document.pageSetup.pageNumberStart = nil
        document = try Self.saved(document)
        #expect(Self.paragraphs(document).compactMap { $0.section?.pageNumberStart } == [8])
        #expect(document.pageSetup.pageNumberStart == nil)
    }

    @Test("New body text cannot overwrite a page layout document")
    func pageLayout() throws {
        var document = try PagesReader.document(from: PagesWriterTests.data("Layout.pages"))
        document.body.append(.paragraph(Paragraph(text: "Not saved")))
        #expect(PagesWriter.hasUnsavableChanges(document))
        #expect(throws: CocoaError.self) { try PagesWriter.files(for: document) }
    }

    @Test("Edits to tables, pictures and headers are told apart from those a Pages document keeps")
    func unsavable() throws {
        let document = try PagesReader.document(from: PagesWriterTests.data("Sample.pages"))
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let typed = Self.editing(document, startingWith: "Final") { $0.inlines.append(Inline(.text(" More."))) }
        #expect(!PagesWriter.hasUnsavableChanges(typed))
        var table = document
        let index = table.body.firstIndex { if case .table = $0 { true } else { false } }!
        guard case .table(var edited) = table.body[index] else { return }
        edited.rows[0].cells[0].blocks = [.paragraph(Paragraph(text: "Changed"))]
        table.body[index] = .table(edited)
        #expect(!PagesWriter.hasUnsavableChanges(table))
        let saved = try PagesReader.document(from: PagesWriter.data(for: table))
        guard case .table(let restored) = saved.body[index] else { Issue.record("Missing table"); return }
        #expect(restored.rows.map { $0.cells.map(\.plainText) } == edited.rows.map { $0.cells.map(\.plainText) })
        edited.rows.removeLast()
        table.body[index] = .table(edited)
        #expect(!PagesWriter.hasUnsavableChanges(table))
        edited.rows[0].isHeader = true
        table.body[index] = .table(edited)
        #expect(PagesWriter.hasUnsavableChanges(table))
        var header = document
        for id in header.headerFooters.keys {
            let text = header.headerFooters[id]?.isFooter == true ? "下部" : "Top 🎼"
            header.headerFooters[id]?.text = text
        }
        #expect(!PagesWriter.hasUnsavableChanges(header))
        let reopened = try Self.saved(header)
        #expect(reopened.headerFooters == header.headerFooters)
        let id = try #require(header.headerFooters.keys.first)
        header.headerFooters[id]?.alignment = .justified
        #expect(PagesWriter.hasUnsavableChanges(header))
        let picture = Self.editing(document, startingWith: "Final") { paragraph in
            paragraph.inlines.append(Inline(.image(InlineImage(relationshipID: "rIdNew", width: 10, height: 10))))
        }
        #expect(PagesWriter.hasUnsavableChanges(picture))
    }

    @Test("Objects placed on the pages stay in the Pages document as they are, and taking one away is told apart")
    func floatingObjects() throws {
        let document = try PagesReader.document(from: PagesWriterTests.data("FloatingObjects.pages"))
        func objects(_ document: WordDocument) -> [InlineImage] {
            document.allParagraphs.flatMap(\.inlines).compactMap { if case .image(let image) = $0.content { image } else { nil } }
        }
        #expect(objects(document).count == 4)
        #expect(!PagesWriter.hasUnsavableChanges(document))
        let typed = Self.editing(document, startingWith: "Floating") { $0.inlines.append(Inline(.text(" More."))) }
        #expect(!PagesWriter.hasUnsavableChanges(typed))
        let saved = try Self.saved(typed, as: "floating-typed.pages")
        #expect(objects(saved).map(\.page) == objects(document).map(\.page))
        #expect(objects(saved).map(\.horizontalOffset) == objects(document).map(\.horizontalOffset))
        #expect(Self.paragraphs(saved)[0].plainText.hasSuffix(" More."))

        let removed = Self.editing(document, startingWith: "Floating") { paragraph in
            paragraph.inlines.removeFirst()
        }
        #expect(PagesWriter.hasUnsavableChanges(removed))
    }

    @Test("Text aligns with the text it was edited from")
    func alignment() {
        let old = Array("one\ntwo\nthree".utf16).map(Int.init)
        let new = Array("one\nTWO two\nthree!".utf16).map(Int.init)
        let matches = PagesTextAlignment.matches(old: old, new: new, isBreak: { $0 == 0x0A })
        #expect(matches.compactMap { $0 }.map { old[$0] } == old)
        #expect(matches.count == new.count)
        let kept = matches.compactMap { $0 }
        #expect(kept == kept.sorted())
    }
}
