import AppKit

/// Whether documents turn dark with the system, as set in Settings.
@MainActor
enum DocumentAppearance {
    static let key = "ShowsDocumentsInDarkMode"
    static let didChange = Notification.Name("DocumentAppearanceDidChange")

    static var showsDarkMode: Bool {
        get { UserDefaults.standard.object(forKey: key) == nil || UserDefaults.standard.bool(forKey: key) }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    /// What the views showing a document are drawn in; nil follows the system.
    static var canvas: NSAppearance? { showsDarkMode ? nil : NSAppearance(named: .aqua) }
}

extension NSMenu {
    /// Opened over a document, a menu would otherwise take on the document's appearance.
    @MainActor func inAppAppearance() -> NSMenu {
        appearance = DocumentAppearance.canvas == nil ? nil : NSApp.effectiveAppearance
        return self
    }
}
