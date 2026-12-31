#if os(macOS)
    import AppKit
    import MercuryKit

    /// Tells Hermes when the user is at this Mac, so a phone set to notify "when I'm away" stays
    /// quiet. Mercury has no notifications on a Mac, so it can only get the user's attention while
    /// it is the active app: leaving it reports that at once, and phones notify again.
    @MainActor
    enum MacPresence {
        /// Far below the 5 minutes after which the plugin counts the user as away.
        private static let interval: Duration = .seconds(60)

        /// Reports for as long as the app runs.
        static func start(for model: AppModel) {
            // One loop sends every report in turn, each with the state at that moment, so a quick
            // switch between apps can't leave an older report as the last word.
            let (wakes, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in wake.yield() }
            }
            // Hermes knows nothing about a client that just connected.
            model.onConnectionReady = { wake.yield() }
            Task {
                // In the background too: a lost report, or a message Hermes receives after the user
                // left (it counts as input), would otherwise keep phones quiet.
                while true {
                    wake.yield()
                    try? await Task.sleep(for: interval)
                }
            }
            Task { [weak model] in
                for await _ in wakes {
                    // An older Hermes refuses the call; the phone then notifies as if the user were away.
                    try? await model?.connection?.reportActivity(
                        idleSeconds: idleSeconds, canAlert: NSApp?.isActive == true && model?.isLocked != true)
                }
            }
        }

        /// Since the last keyboard or pointer input in any app (`kCGAnyInputEventType`).
        private static var idleSeconds: TimeInterval {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        }
    }
#endif
