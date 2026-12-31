import Foundation

extension AppModel {
    var isLocked: Bool { appLock?.isLocked ?? false }

    /// For anything from outside the app that opens a chat: a notification tap
    /// or a Shortcut goes where it was going once the user has unlocked.
    func whenUnlocked(_ action: @escaping @MainActor () -> Void) {
        if let appLock { appLock.whenUnlocked(action) } else { action() }
    }

    /// The voice prompt's sheet is on screen again: its notification can go.
    func appUnlocked() { voicePromptNotifier.appBecameActive() }
}
