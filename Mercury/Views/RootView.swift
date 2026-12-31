import MercuryKit
import SwiftUI

/// One window's root. Each window owns its navigation (#112): the route
/// lives here, per scene, not on the app-wide model — so opening a session
/// in one window leaves every other window's conversation where it was.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var navigation = WindowNavigation()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if model.isConnected {
                ConnectedView()
            } else {
                ConnectView()
            }
        }
        .environment(navigation)
        // The menu bar's New Session acts on the focused window's
        // navigation; nil (no key window) disables it.
        .focusedSceneValue(\.windowNavigation, navigation)
        .onAppear { model.register(navigation) }
        // A Live Activity was tapped: its chat opens once the app is unlocked.
        .onOpenURL { url in model.whenUnlocked { Task { await model.openAgentActivity(url) } } }
        // Something shared from another app: ask which chat gets it, once unlocked.
        .onChange(of: scenePhase == .active && model.isConnected && !model.isLocked, initial: true) { _, ready in
            if ready { model.offerShare(in: navigation) }
        }
        .onChange(of: model.isLocked) { _, locked in
            if !locked { model.appUnlocked() }
        }
        .onChange(of: navigation.route) { model.routeChanged(in: navigation) }
        .onChange(of: model.shareArrivals) {
            if scenePhase == .active { model.offerShare(in: navigation) }
        }
        .onChange(of: scenePhase) { _, phase in
            // Another window may be the next one on screen.
            if phase == .background { navigation.shareOffer = nil }
        }
        .sheet(
            item: Binding(
                get: { model.isConnected ? navigation.shareOffer : nil },
                // Losing the connection also closes it, and isn't Not Now.
                set: { if $0 == nil, model.isConnected { model.deferShares(in: navigation) } })
        ) { share in
            ShareTargetSheet(share: share)
                .environment(model)
                .environment(navigation)
        }
        .alert(
            "Switch servers?",
            isPresented: Binding(
                get: { model.pendingPushSwitch != nil },
                set: { if !$0 { model.cancelPushSwitch() } }),
            presenting: model.pendingPushSwitch
        ) { pending in
            Button("Switch", role: .destructive) { model.confirmPushSwitch(pending) }
            Button("Cancel", role: .cancel) { model.cancelPushSwitch() }
        } message: { pending in
            Text("\(pending.fromNotification ? "This notification is from \(pending.toName). Switch from \(pending.fromName)?" : "Switch from \(pending.fromName) to \(pending.toName)?") Switching ends voice conversations, interrupts running turns, and discards messages that haven't gone out, files still being attached and drafts that couldn't be saved.")
        }
    }
}

extension FocusedValues {
    /// The focused window's navigation, for scene-targeted menu commands.
    var windowNavigation: WindowNavigation? {
        get { self[WindowNavigationKey.self] }
        set { self[WindowNavigationKey.self] = newValue }
    }

    private struct WindowNavigationKey: FocusedValueKey {
        typealias Value = WindowNavigation
    }
}

/// The connected shell: split view on regular widths (iPad/Mac/Vision),
/// drill-in stack on iPhone.
struct ConnectedView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowNavigation.self) private var navigation
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                #if os(macOS)
                    .navigationSplitViewColumnWidth(min: 240, ideal: 300)
                #endif
                // iPhone's stack shows the sidebar on its own, so the bar
                // rides there too; split layouts keep it on the detail.
                .safeAreaInset(edge: .top, spacing: 0) {
                    if isCompact { voiceBar }
                }
        } detail: {
            detail
                .safeAreaInset(edge: .top, spacing: 0) { voiceBar }
        }
        .overlay(alignment: .bottom) {
            ConnectionBannerView()
        }
        .keepScreenAwake(while: model.voiceConversation != nil)
    }

    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var sizeClass
        private var isCompact: Bool { sizeClass == .compact }
    #else
        private var isCompact: Bool { false }
    #endif

    @ViewBuilder private var voiceBar: some View {
        if let host = model.voiceConversation, navigation.route != .voice {
            VoiceConversationBar(host: host)
        }
    }

    @ViewBuilder private var detail: some View {
        switch navigation.route {
        case .session(let session):
            ChatView(mode: .resume(session))
                .id(session.storedKey)
        case .newSession(let cwd, let request):
            // Keyed by the request, not the cwd (#97): every New Session
            // action gets a fresh ChatView and create task, while view
            // refreshes of the same request never create twice.
            ChatView(mode: .create(cwd: cwd, title: nil))
                .id("new-session-\(request)")
        case .botChat(let target):
            // The canonical chat is resolved inside begin(.bot) by the
            // exact-title registry lookup — never from the roster row,
            // which can be stale. The row's sighting only rides along so
            // an empty lookup that contradicts it fails closed.
            ChatView(
                mode: .bot(
                    profile: target.profile,
                    expectCanonical: target.storedID != nil),
                botContext: .init(
                    profile: target.profile, displayTitle: target.displayTitle,
                    kickoff: target.kickoff)
            )
            .id("bot-\(target.profile)")
        case .voice:
            VoiceConversationScreen()
        case nil:
            ContentUnavailableView(
                "No Session Selected",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Pick a session from the sidebar or start a new one."))
        }
    }
}
