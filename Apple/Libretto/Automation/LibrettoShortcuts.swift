import AppIntents

/// The actions Siri and Spotlight offer by phrase, without a shortcut being built first.
@available(iOS 27.3, macOS 27.3, *)
struct LibrettoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenDocumentIntent(),
            phrases: [
                "Open \(\.$target) in \(.applicationName)",
                "Open a document in \(.applicationName)",
            ],
            shortTitle: LocalizedStringResource("Intent.Open.Title", table: "Intents"),
            systemImageName: "doc.text"
        )
        AppShortcut(
            intent: AddToDocumentIntent(),
            phrases: [
                "Add to \(\.$document) in \(.applicationName)",
                "Add to a document in \(.applicationName)",
            ],
            shortTitle: LocalizedStringResource("Intent.Add.Title", table: "Intents"),
            systemImageName: "text.append"
        )
        AppShortcut(
            intent: CreateDocumentIntent(),
            phrases: [
                "Create a document in \(.applicationName)",
                "New \(.applicationName) document",
            ],
            shortTitle: LocalizedStringResource("Intent.Create.Title", table: "Intents"),
            systemImageName: "doc.badge.plus"
        )
    }
}
