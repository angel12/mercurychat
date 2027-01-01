import ChatCore
import GadgetCore
import SwiftUI

@main
struct MercuryApp: App {
    @State private var model: AppModel
    #if os(macOS)
        /// The global mute shortcut (Settings › Voice).
        @State private var hotKeys: VoiceHotKeyController
    #endif
    #if os(macOS)
        @NSApplicationDelegateAdaptor(VoiceMessageDelegate.self) private var quitDelegate
    #endif
    #if os(iOS) || os(visionOS)
        @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    #if os(iOS)
        /// Hermes Gadgets over Bluetooth. Made at launch so the relay's state
        /// restoration finds its central; Bluetooth itself (and its permission
        /// prompt) comes up only once there is a gadget or Gadgets opens.
        @State private var gadgets = MercuryApp.makeGadgets()
    #endif
    @Environment(\.scenePhase) private var scenePhase
    /// App Lock, and what covers the windows while it's on.
    private let lock: AppLock
    private let lockCovers: LockCovers

    init() {
        MediaClipCache.removeLocalCopies()
        VoiceMessageRecorder.removeLeftovers()
        #if os(iOS)
            let model = AppModel(draftStore: .live(), shareInbox: .live())
        #else
            let model = AppModel(draftStore: .live())
        #endif
        _model = State(initialValue: model)
        let lock = AppLock(authenticator: LocalAuthenticator())
        model.appLock = lock
        self.lock = lock
        lockCovers = LockCovers(lock: lock)
        #if os(iOS)
            ShareInbox.onArrival { [weak model] in model?.shareArrived() }
        #endif
        NotificationCenter.default.addObserver(
            forName: Self.willTerminate, object: nil, queue: nil
        ) { [weak model] _ in
            // Posted on the main thread.
            MainActor.assumeIsolated { model?.appWillTerminate() }
        }
        // Shortcuts and Siri reach the voice conversation through this.
        VoiceIntentBridge.shared = model
        #if os(iOS) || os(visionOS)
            AppDelegate.launchedModel = model
        #endif
        #if os(macOS)
            let hotKeys = VoiceHotKeyController(
                store: VoiceHotKeyStore(defaults: .standard), registrar: CarbonHotKeyRegistrar())
            hotKeys.onPress = { [weak model] in
                Task { _ = try? await model?.intentSetMute(nil) }
            }
            model.onVoiceActiveChanged = { [weak hotKeys] active in hotKeys?.isArmed = active }
            _hotKeys = State(initialValue: hotKeys)
            MacPresence.start(for: model)
        #endif
    }

    #if os(macOS)
        private static let willTerminate = NSApplication.willTerminateNotification
    #else
        private static let willTerminate = UIApplication.willTerminateNotification
    #endif

    var body: some Scene {
        mainScene

        #if os(macOS)
            Settings {
                SettingsView(lock: lock)
                    .background(LockWindowHook(covers: lockCovers))
                    .environment(model)
                    .environment(hotKeys)
            }
        #endif
    }

    #if os(iOS)
        /// Gadgets with the phone relay on: the central exists from launch, so
        /// state restoration finds it (gadget BLE Plan 4).
        private static func makeGadgets() -> GadgetManager {
            let background = RelayBackgroundTime()
            let gadgets = GadgetManager(
                central: CoreBluetoothGadgetCentral(), store: GadgetStore(),
                relaySocket: { URLSessionRelaySocket() },
                opusDecoder: { OpusPacketDecoder() },
                keepAwake: { background.setActive($0) })
            background.onExpire = { [weak gadgets] in gadgets?.backgroundTimeRanOut() }
            return gadgets
        }
    #endif

    /// The chat window group's id, for New Window (`openWindow`).
    static let mainWindowID = "main"

    private var mainScene: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            RootView()
                .environment(model)
                #if os(macOS)
                    .background(LockWindowHook(covers: lockCovers))
                #endif
                #if os(iOS)
                    .environment(gadgets)
                #endif
                .task {
                    #if os(iOS) || os(visionOS)
                        appDelegate.model = model
                    #endif
                    #if os(iOS)
                        await model.push.applicationDidLaunch()
                    #endif
                    await model.autoConnectOnLaunch()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // Skip any reconnect backoff the moment the app is visible again.
            if phase == .active { model.appBecameActive() }
            if phase != .active { model.appLeavingForeground() }
            if phase == .background { model.appEnteredBackground() }
        }
        .commands {
            MercuryCommands(model: model)
        }
    }
}

#if os(macOS)
    /// Quitting waits for a voice message being recorded to get into its
    /// draft, which `appWillTerminate` then saves. Locking the screen ends it.
    final class VoiceMessageDelegate: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) {
            // At once, even when another app is in front.
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(screenLocked), name: Notification.Name("com.apple.screenIsLocked"),
                object: nil, suspensionBehavior: .deliverImmediately)
        }

        @objc private func screenLocked() {
            Task { await VoiceMessageRecorder.Turn.shared.end() }
        }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            guard VoiceMessageRecorder.Turn.shared.isTaken else { return .terminateNow }
            Task {
                await VoiceMessageRecorder.Turn.shared.end()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }
#endif

/// File-menu commands (#112). The WindowGroup's default New Window also
/// claims ⌘N, so the group is replaced: New Session keeps ⌘N and acts on the
/// focused window only (the hermes desktop mapping), New Window moves to ⇧⌘N.
struct MercuryCommands: Commands {
    let model: AppModel
    @FocusedValue(\.windowNavigation) private var navigation
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Session") {
                if let navigation { model.requestNewSession(in: navigation) }
            }
            .keyboardShortcut("n")
            .disabled(navigation == nil || !model.isConnected || model.isLocked)

            if supportsMultipleWindows {
                Button("New Window") {
                    openWindow(id: MercuryApp.mainWindowID)
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            }
        }
    }
}
