#if os(iOS) || os(visionOS)
    import SwiftUI
    import UIKit

    /// Covers every scene with a window of its own, above its sheets, alerts
    /// and keyboard. UIKit's notifications rather than `scenePhase`: they come
    /// before the system takes the app switcher's picture, and the cover is in
    /// place when they return.
    @MainActor
    final class LockCovers {
        private let lock: AppLock
        private var covers: [ObjectIdentifier: Cover] = [:]
        private var presence: [ObjectIdentifier: AppLock.Presence] = [:]

        init(lock: AppLock) {
            self.lock = lock
            lock.onChange = { [weak self] in self?.updateAll() }

            observe(UIScene.willConnectNotification) { $0.scene($1, is: .inactive) }
            observe(UIScene.willEnterForegroundNotification) {
                $0.lock.returned()
                $0.scene($1, is: .inactive)
            }
            observe(UIScene.didActivateNotification) { $0.scene($1, is: .active) }
            observe(UIScene.willDeactivateNotification) {
                $0.lock.becameInactive()
                $0.scene($1, is: .inactive)
            }
            observe(UIScene.didEnterBackgroundNotification) { $0.scene($1, is: .background) }
            observe(UIScene.didDisconnectNotification) { covers, object in
                guard let scene = object as? UIScene else { return }
                covers.presence[ObjectIdentifier(scene)] = nil
                covers.covers.removeValue(forKey: ObjectIdentifier(scene))?.hide()
            }
            // A window that opens while its scene is covered.
            observe(UIWindow.didBecomeVisibleNotification) { covers, object in
                guard let scene = (object as? UIWindow)?.windowScene else { return }
                covers.covers[ObjectIdentifier(scene)]?.hideOthers()
            }
            // Only once every scene is in the background: one window put away
            // isn't leaving the app.
            observe(UIApplication.didEnterBackgroundNotification) { covers, _ in covers.lock.left(inBackground: true) }
            observe(UIApplication.didBecomeActiveNotification) { covers, _ in
                covers.lock.returned()
                Task { await covers.lock.becameActive() }
            }
        }

        private func observe(
            _ name: Notification.Name, _ action: @escaping @MainActor (LockCovers, Any?) -> Void
        ) {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                nonisolated(unsafe) let object = note.object
                // UIKit posts these on the main thread.
                MainActor.assumeIsolated {
                    if let self { action(self, object) }
                }
            }
        }

        private func scene(_ object: Any?, is state: AppLock.Presence) {
            guard let scene = object as? UIWindowScene, scene.session.role == .windowApplication else { return }
            presence[ObjectIdentifier(scene)] = state
            update(scene)
        }

        private func updateAll() {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes
            where presence[ObjectIdentifier(scene)] != nil { update(scene) }
        }

        private func update(_ scene: UIWindowScene) {
            let id = ObjectIdentifier(scene)
            var state = presence[id] ?? .active
            #if os(visionOS)
                // No app switcher pictures here, and an inactive window stays in view.
                if state == .inactive { state = .active }
            #endif
            guard lock.covers(state) else {
                covers[id]?.hide()
                return
            }
            let cover = covers[id] ?? Cover(scene: scene, lock: lock)
            covers[id] = cover
            // Taking the keyboard away for a glance at Control Center would
            // close it, so only when the app is locked or gone.
            cover.show(takingKeyboard: lock.isLocked || state == .background)
        }
    }

    @MainActor
    private final class Cover {
        private let window: UIWindow
        private weak var scene: UIWindowScene?
        private weak var previousKey: UIWindow?
        /// The scene's own windows, with how they looked. Hidden from VoiceOver
        /// too, and on visionOS from in front of the cover, where sheets float.
        /// Not `isHidden`, which would tell their views they disappeared.
        private var others: [(window: UIWindow, alpha: CGFloat, silent: Bool)] = []

        init(scene: UIWindowScene, lock: AppLock) {
            self.scene = scene
            window = UIWindow(windowScene: scene)
            let host = UIHostingController(rootView: LockScreenView(lock: lock))
            #if os(visionOS)
                host.view.backgroundColor = .clear
            #else
                host.view.backgroundColor = .systemBackground
            #endif
            window.rootViewController = host
            window.windowLevel = .alert + 1000
            window.accessibilityViewIsModal = true
        }

        func show(takingKeyboard: Bool) {
            let wasHidden = window.isHidden
            window.isHidden = false
            hideOthers()
            if takingKeyboard, !window.isKeyWindow {
                if let key = scene?.keyWindow, key !== window { previousKey = key }
                window.makeKey()
            }
            if wasHidden {
                window.layoutIfNeeded()
                UIAccessibility.post(notification: .screenChanged, argument: window.rootViewController?.view)
            }
        }

        func hideOthers() {
            guard !window.isHidden, let scene else { return }
            for other in scene.windows where other !== window && !others.contains(where: { $0.window === other }) {
                others.append((other, other.alpha, other.accessibilityElementsHidden))
                other.alpha = 0
                other.accessibilityElementsHidden = true
            }
        }

        func hide() {
            guard !window.isHidden else { return }
            let own = previousKey ?? others.first { $0.window.windowLevel == .normal }?.window
            for other in others {
                other.window.alpha = other.alpha
                other.window.accessibilityElementsHidden = other.silent
            }
            others = []
            if window.isKeyWindow { own?.makeKey() }
            previousKey = nil
            window.isHidden = true
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }
#endif
