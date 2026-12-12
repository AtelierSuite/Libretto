import AppIntents
import LibrettoEngine
import SwiftUI

extension View {
    /// Tells Siri which document is on screen, and hands it to Siri and
    /// Spotlight as it opens and goes out of sight, so changes made meanwhile are found.
    func documentOnScreen(_ document: WordDocument, at fileURL: URL?) -> some View {
        modifier(DocumentOnScreen(document: document, fileURL: fileURL))
    }
}

private struct DocumentOnScreen: ViewModifier {
    let document: WordDocument
    let fileURL: URL?
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        if #available(iOS 27.3, *) {
            content
                .appEntityIdentifier(fileURL.map(DocumentLibrary.entityIdentifier(for:)))
                .onAppear { remember(isCurrent: true) }
                .onChange(of: scenePhase) { _, phase in
                    guard let fileURL else { return }
                    if phase == .active {
                        DocumentLibrary.makeCurrent(fileURL)
                    } else if phase == .background {
                        remember(isCurrent: false)
                    }
                }
                .onDisappear { remember(isCurrent: false) }
        } else {
            content
        }
    }

    @available(iOS 27.3, *)
    private func remember(isCurrent: Bool) {
        guard let fileURL else { return }
        DocumentLibrary.remember(document, at: fileURL, isCurrent: isCurrent)
    }
}
