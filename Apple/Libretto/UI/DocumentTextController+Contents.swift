import LibrettoEngine
import UIKit

extension DocumentTextController {
    /// Puts a table of contents in before the paragraph at the selection,
    /// built from the headings, and numbers its pages.
    func insertTableOfContents() {
        flush()
        let location = textView.selectedRange.location
        let id = paragraphModel(for: paragraphRange(at: location)).id
        let entries = contentsEntries()
        let index = document.body.firstIndex { $0.id == id } ?? document.body.count
        document.body.insert(contentsOf: TableOfContents.paragraphs(entries, styles: &document.styles, pages: [:], width: Int(context.contentWidth * 20)), at: index)
        state?.pendingScope = .insertion
        render()
        onChange?(document)
        updateTableOfContents()
    }

    /// Builds the table of contents afresh from the headings, with the pages they are on now.
    func updateTableOfContents() {
        flush()
        for _ in 0..<2 {
            let environment = fieldEnvironment()
            guard document.refreshFields(environment: environment) else { break }
            state?.pendingScope = .other
            render()
            onChange?(document)
        }
    }

    /// The headings to list, levels one to three, each with the hidden bookmark the contents link to.
    private func contentsEntries() -> [TableOfContents.Entry] {
        headings.filter { $0.level <= 3 }.map { heading in
            TableOfContents.Entry(
                level: heading.level, text: heading.text,
                bookmark: bookmarkHeading(heading, prefix: "_Toc") { $0.hasPrefix("_Toc") }
            )
        }
    }
}
