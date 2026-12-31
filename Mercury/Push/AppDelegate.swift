#if os(iOS) || os(visionOS)
    import MercuryKit
    import UIKit
    import UserNotifications

    /// APNs and notification-center callbacks, forwarded to AppModel / PushCoordinator.
    /// `PushPayload` (Sendable) is decoded off the main actor and crosses into it.
    @MainActor
    final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
        /// Set by MercuryApp's first `.task`.
        weak var model: AppModel? {
            didSet {
                guard model != nil, let payload = pendingPayload else { return }
                pendingPayload = nil
                Task { await open(payload) }
            }
        }

        /// Set as the app starts. Unlike `model`, there even when iOS launches the app in the
        /// background, without a window, for a notification action.
        static weak var launchedModel: AppModel?

        /// A tap that arrived before `model` was set (cold launch); latest wins.
        private var pendingPayload: PushPayload?

        func application(
            _ application: UIApplication,
            didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
        ) -> Bool {
            UNUserNotificationCenter.current().delegate = self
            // One call: it replaces every category registered before.
            UNUserNotificationCenter.current().setNotificationCategories(
                PushNotificationActions.categories.union([SystemVoiceNotificationCenter.category]))
            return true
        }

        func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
            guard let model else { return }
            Task { await model.push.didRegister(deviceToken: deviceToken) }
        }

        func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
            model?.push.didFailToRegister(error)
        }

        // The completion-handler forms, not the async ones: UIKit asserts that these completion
        // handlers run on the main thread, and the async forms' bridging called them from a
        // background thread once the work finished — tapping a notification aborted the app.

        nonisolated func userNotificationCenter(
            _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
        ) {
            if notification.request.content.userInfo[VoicePromptNotifier.promptKeyInfo] != nil {
                nonisolated(unsafe) let done = completionHandler
                Task { @MainActor in
                    // In the foreground the sheet is on screen, except behind the lock.
                    done(self.model?.isLocked == true ? [.banner, .sound, .list] : [])
                }
                return
            }
            if notification.request.identifier.hasPrefix(PushNotificationActions.failurePrefix) {
                // Always shown: it may hold the only copy of a reply that wasn't sent.
                completionHandler([.banner, .sound, .list])
                return
            }
            let payload = PushPayload(userInfo: notification.request.content.userInfo)
            nonisolated(unsafe) let done = completionHandler
            Task { @MainActor in
                var show = true
                if let payload { show = await self.shouldPresent(payload) }
                done(show ? [.banner, .sound, .list] : [])
            }
        }

        nonisolated func userNotificationCenter(
            _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
            withCompletionHandler completionHandler: @escaping () -> Void
        ) {
            let info = response.notification.request.content.userInfo
            if let key = info[VoicePromptNotifier.promptKeyInfo] as? String {
                let action = VoicePromptNotifier.action(forIdentifier: response.actionIdentifier)
                nonisolated(unsafe) let done = completionHandler
                Task { @MainActor in
                    self.model?.handleVoiceNotification(promptKey: key, action: action)
                    done()
                }
                return
            }
            let payload = PushPayload(userInfo: info)
            nonisolated(unsafe) let done = completionHandler
            if let payload, let answer = PushNotificationActions.answer(to: response) {
                // The buttons and the reply come in here; iOS keeps the app running until `done`.
                let shown = PushPreviewPresentation(shownIn: response.notification.request.content)
                nonisolated(unsafe) let userInfo = info
                Task { @MainActor in
                    if let failure = await Self.launchedModel?.answerPush(answer, payload: payload, shown: shown) {
                        await PushNotificationActions.post(failure, userInfo: userInfo)
                    }
                    done()
                }
                return
            }
            Task { @MainActor in
                // Acknowledge right away; routing may wait for a connection or a server switch.
                if let payload { Task { await self.open(payload) } }
                done()
            }
        }

        private func shouldPresent(_ payload: PushPayload) async -> Bool {
            guard let model else { return true }
            let route = await model.push.route(for: payload)
            return model.shouldPresentPush(
                route,
                // Behind the lock no chat is on screen to show it instead.
                appActive: UIApplication.shared.applicationState == .active && !model.isLocked)
        }

        private func open(_ payload: PushPayload) async {
            guard let model else {
                pendingPayload = payload
                return
            }
            guard !model.isLocked else {
                model.whenUnlocked { [weak self] in Task { await self?.open(payload) } }
                return
            }
            let route = await model.push.route(for: payload)
            await model.openPushRoute(route)
        }
    }
#endif
