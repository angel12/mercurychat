import Foundation

#if os(iOS) || os(visionOS)
    import UIKit
#endif

/// Asks the OS to keep the app running for a while after it leaves the
/// screen. iOS suspends a backgrounded app within seconds and reclaims its
/// sockets, so without this even a quick app switch costs the gateway
/// WebSocket and a full redial on return.
@MainActor
protocol BackgroundTaskRunning: AnyObject {
    /// A token for `end(_:)`, or nil when the OS granted nothing.
    /// `expiration` runs on the main thread when the time is up; it must
    /// end the task or iOS terminates the app.
    func begin(name: String, expiration: @escaping @MainActor () -> Void) -> Int?
    func end(_ token: Int)
}

enum BackgroundTasks {
    /// The platform's runner; nil where apps aren't suspended (macOS).
    static func live() -> (any BackgroundTaskRunning)? {
        #if os(iOS) || os(visionOS)
            UIKitBackgroundTasks()
        #else
            nil
        #endif
    }
}

#if os(iOS) || os(visionOS)
    @MainActor
    final class UIKitBackgroundTasks: BackgroundTaskRunning {
        func begin(name: String, expiration: @escaping @MainActor () -> Void) -> Int? {
            let id = UIApplication.shared.beginBackgroundTask(withName: name) {
                // UIKit calls the expiration handler on the main thread.
                MainActor.assumeIsolated { expiration() }
            }
            return id == .invalid ? nil : id.rawValue
        }

        func end(_ token: Int) {
            UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token))
        }
    }
#endif
