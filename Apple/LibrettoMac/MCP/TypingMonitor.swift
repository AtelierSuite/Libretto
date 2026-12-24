import AppKit

/// Knows which windows the person has just been typing in.
@MainActor
final class TypingMonitor {
    static let shared = TypingMonitor()
    /// How long after the last key the person counts as done.
    static let pause: TimeInterval = 2

    private let typed = NSMapTable<NSWindow, NSNumber>.weakToStrongObjects()

    private init() {
        // Keys, as not all typing is put in by AppKit; changes, as with dictation, which has no keys.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if !event.modifierFlags.contains(.command) { self?.note(event.window) }
            return event
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(textChanged(_:)), name: NSText.didChangeNotification, object: nil
        )
    }

    @objc private func textChanged(_ notification: Notification) { note((notification.object as? NSText)?.window) }

    private func note(_ window: NSWindow?) {
        // A popover's window belongs to the one it opened from.
        for window in sequence(first: window, next: { $0?.parent }) {
            guard let window else { return }
            typed.setObject(ProcessInfo.processInfo.systemUptime as NSNumber, forKey: window)
        }
    }

    func isTyping(in windows: [NSWindow]) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return windows.contains { window in
            if let last = typed.object(forKey: window), now - last.doubleValue < Self.pause { return true }
            // What an input method is composing isn't text yet, however long it is left.
            return ([window] + (window.childWindows ?? [])).contains {
                ($0.firstResponder as? NSTextView)?.hasMarkedText() == true
            }
        }
    }
}
