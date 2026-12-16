import ChatCore
import MercuryKit
import PhotosUI
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// The heart of the app: one session's streaming transcript + composer.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let mode: ChatController.Mode
    /// Stable identity for the .task that creates the controller.
    let sessionKey: String
    /// Set when this chat is a bot's canonical Bot Chat: pins the profile
    /// (create mode would otherwise fall back to the sidebar's selected
    /// profile), captions the chat with the bot's name, and arms the
    /// never-fork composer policy.
    var botContext: BotChatContext?

    struct BotChatContext {
        var profile: String
        var displayTitle: String
        /// Just created: open with the bot's self-introduction.
        var kickoff = false
    }

    @State private var controller: ChatController?
    /// One shared sheet slot — stacked SwiftUI sheets fault.
    @State private var activeSheet: ChatSheet?

    enum ChatSheet: Identifiable {
        case clarify(ClarifyRequest)
        case sudo(SudoRequest)
        case secret(SecretRequest)

        var id: String {
            switch self {
            case .clarify(let request): return "clarify-\(request.requestID)"
            case .sudo(let request): return "sudo-\(request.requestID)"
            case .secret(let request): return "secret-\(request.requestID)"
            }
        }
    }

    var body: some View {
        Group {
            if let controller {
                ChatContentView(
                    controller: controller, activeSheet: $activeSheet,
                    botContext: botContext)
            } else {
                ProgressView("Opening session…")
            }
        }
        .task(id: sessionKey) {
            // nil = disconnected before this body ran: keep the progress
            // placeholder; RootView swaps to the connect screen.
            guard let chat = model.openChat(profile: profileForMode) else { return }
            chat.isCanonicalBotChat = botContext != nil
            controller = chat
            await chat.begin(mode)
            if botContext?.kickoff == true {
                await chat.sendKickoffIfFresh()
            }
        }
        .onDisappear {
            if let controller { model.closeChat(controller) }
        }
        .sheet(item: $activeSheet) { sheet in
            if let controller {
                Group {
                    switch sheet {
                    case .clarify(let request):
                        if request.isBatch {
                            BatchClarifySheet(controller: controller, request: request)
                        } else {
                            ClarifySheet(controller: controller, request: request)
                        }
                    case .sudo(let request):
                        SudoSheet(
                            request: request,
                            submit: { await sendSudo(request, $0, controller: controller) },
                            decline: { await sendSudo(request, "", controller: controller) })
                    case .secret(let request):
                        SecretSheet(
                            request: request,
                            submit: { await sendSecret(request, $0, controller: controller) },
                            decline: { await sendSecret(request, "", controller: controller) })
                    }
                }
                // A swipe-dismiss would hide the prompt while the agent
                // stays blocked (the pending request outlives the sheet and
                // nothing re-presents it) — answering, even with "Skip", is
                // the only way out.
                .interactiveDismissDisabled()
            }
        }
    }

    private func sendSudo(
        _ request: SudoRequest, _ password: String, controller: ChatController
    ) async -> CredentialSubmitOutcome {
        switch await controller.respondSudo(requestID: request.requestID, password: password) {
        case .delivered, .expired:
            return controller.store.pendingSudo == nil ? .done : .stay
        case .failed:
            return .failed(
                controller.errorMessage ?? "The password didn't reach the server — try again.")
        }
    }

    private func sendSecret(
        _ request: SecretRequest, _ value: String, controller: ChatController
    ) async -> CredentialSubmitOutcome {
        switch await controller.respondSecret(requestID: request.requestID, value: value) {
        case .delivered, .expired:
            return controller.store.pendingSecret == nil ? .done : .stay
        case .failed:
            return .failed(
                controller.errorMessage ?? "The credential didn't reach the server — try again.")
        }
    }

    private var profileForMode: String? {
        if let botContext { return botContext.profile }
        if case .resume(let session) = mode { return session.profile }
        return nil
    }
}

/// Rendered once the controller exists.
private struct ChatContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowNavigation.self) private var navigation
    @Bindable var controller: ChatController
    @Binding var activeSheet: ChatView.ChatSheet?
    /// Set for a canonical Bot Chat: captions the chat with the bot's name
    /// (desktop parity) and offers the Routines sheet from the toolbar.
    var botContext: ChatView.BotChatContext?
    @State private var routinesShown = false
    @State private var branchFailure: BranchFailure?
    @State private var playingClip: MessageAttachment?
    @State private var settingsShown = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var isOnScreen = false

    private var titleOverride: String? { botContext?.displayTitle }
    @State private var composerText = ""
    @State private var renameShown = false
    @State private var renameText = ""
    /// Scroll-pinning bookkeeping. Every field is read and written only inside
    /// gesture/preference/onChange callbacks, never in `body` — so it lives in
    /// a plain class on purpose. As `@State` value fields, the per-frame
    /// writes (bottom distance changes on every scrolled point) invalidated
    /// the whole transcript body 120×/s, which showed up as app-wide lag.
    @State private var scroll = TranscriptScrollState()
    /// Staged attachments live one level ABOVE the composer so the whole chat
    /// surface — transcript included — can be a drop target (#3). The composer
    /// still owns every other interaction with them.
    @State private var attachments = ComposerAttachments()
    @State private var isDropTargeted = false
    /// "Expand work logs" (Settings): folds the reader never touched start open.
    @AppStorage(WorkLog.expandPreferenceKey) private var expandWorkLogs = false

    /// The status card (background tasks, queue) or a prompt card is above
    /// the composer: the todo panel stays on one line beside them.
    private var sharesComposerSpace: Bool {
        let store = controller.store
        return QueuePanel.isShown(store) || !controller.status.groups.isEmpty
            || store.pendingApproval != nil || store.pendingConnection != nil
    }

    // `body` is split in two: one modifier chain this long made the iOS
    // type checker give up ("unable to type-check this expression in
    // reasonable time").
    var body: some View {
        chatSurface
        .sheet(isPresented: $settingsShown) {
            SessionSettingsView(controller: controller)
        }
        .animation(.easeInOut(duration: 0.12), value: isDropTargeted)
        // The drop destination sits on the WHOLE chat surface, not just the
        // composer strip: dropping a file anywhere in the window attaches it.
        // Finder/Files deliver file URLs of ANY type (filename preserved, read
        // under security scope, classified by kind), other apps deliver raw
        // image Data — `onDrop` takes both content types at once. One
        // destination, not two: stacked `.dropDestination` modifiers on the
        // same view register a single delegate, so the second would shadow
        // the first.
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            attachments.loadProviders(providers)
            return !providers.isEmpty
        }
        .navigationTitle(titleOverride ?? controller.store.title ?? "Session")
        #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { headerChips }
        .alert("Rename Session", isPresented: $renameShown) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                Task { await controller.rename(renameText) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $routinesShown) {
            if let botContext {
                RoutinesSheet(profile: botContext.profile, title: botContext.displayTitle)
            }
        }
        .onChange(of: controller.store.pendingClarify) { _, request in
            if let request { activeSheet = .clarify(request) } else if isClarify { activeSheet = nil }
        }
        .onChange(of: controller.store.pendingSudo) { _, request in
            if let request { activeSheet = .sudo(request) } else if isSudo { activeSheet = nil }
        }
        .onChange(of: controller.store.pendingSecret) { _, request in
            if let request { activeSheet = .secret(request) } else if isSecret { activeSheet = nil }
        }
        .alert(
            "Couldn't branch this chat",
            isPresented: Binding(get: { branchFailure != nil }, set: { if !$0 { branchFailure = nil } }),
            presenting: branchFailure
        ) { failure in
            Button("Retry") { startBranch(failure.request) }
            Button("Cancel", role: .cancel) {}
        } message: { failure in
            Text(failure.message)
        }
    }

    /// The chat column and the modifiers that keep it and the controller in step.
    private var chatSurface: some View {
        VStack(spacing: 0) {
            transcript
                .environment(\.branchAction, branchAction)
                .environment(\.openForkParent, openForkParent)
                .environment(\.playClip, playClip)
            promptCards
            SessionStatusStack(controller: controller)
            TodoPanel(controller: controller, forceCollapsed: sharesComposerSpace)
            ComposerView(
                controller: controller, text: $composerText, attachments: attachments)
        }
        .overlay { dropTarget }
        .sheet(item: $playingClip) { attachment in
            ClipPlayerSheet(attachment: attachment) { [controller] attachment in
                try await controller.playableClipURL(for: attachment)
            }
        }
        .onChange(of: composerText) { _, text in
            controller.hasUnsentDraft = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // Slash commands that need the view: bare /model or /reasoning open
        // the settings, /undo hands back a draft, /new opens a fresh chat.
        .onChange(of: controller.settingsRequested) { _, requested in
            guard requested else { return }
            controller.settingsRequested = false
            settingsShown = true
        }
        .onChange(of: controller.composerPrefill) { _, prefill in
            guard let prefill else { return }
            controller.composerPrefill = nil
            composerText = prefill
        }
        .onAppear {
            isOnScreen = true
            controller.setStatusActive(scenePhase == .active)
            controller.onNewChatRequested = { [model, navigation] in
                model.requestNewSession(in: navigation)
            }
        }
        .onDisappear { isOnScreen = false; controller.setStatusActive(false) }
        .onChange(of: scenePhase) { _, phase in
            controller.setStatusActive(isOnScreen && phase == .active)
        }
    }

    private var isClarify: Bool {
        if case .clarify = activeSheet { return true }
        return false
    }
    private var isSudo: Bool {
        if case .sudo = activeSheet { return true }
        return false
    }
    private var isSecret: Bool {
        if case .secret = activeSheet { return true }
        return false
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            // List (UICollectionView-backed) instead of ScrollView+LazyVStack
            // ON PURPOSE: LazyVStack re-runs a whole-container item-phase pass
            // on every layout change, and with a long transcript the pass
            // costs more than a frame — merely SCROLLING across the lazy
            // container's estimated span livelocked a device for over a
            // minute (Time Profiler: 47% LazyLayout, 29% Text.sizeThatFits,
            // zero app frames). List virtualizes with per-row height caching
            // and never pays whole-container passes.
            let base = List {
                transcriptItems(proxy)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // Zero-height rows (collapsed work logs, waiting echoes) must
            // really be zero: a plain List pads every row to its default
            // minimum (~44pt), which left a blank band under each fold.
            .environment(\.defaultMinListRowHeight, 0)

            Group {
                if #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) {
                    base.onScrollGeometryChange(for: BottomGeometry.self) { geo in
                        BottomGeometry(
                            distance: geo.contentSize.height - geo.visibleRect.maxY,
                            contentHeight: geo.contentSize.height)
                    } action: { [scroll] old, new in
                        // Distinguish "content grew under me" from "the
                        // user scrolled": streaming appends re-measure rows
                        // and produce distance jumps with zero user input —
                        // those must never release the pin.
                        scroll.update(
                            bottomDistance: new.distance,
                            contentGrew: new.contentHeight != old.contentHeight)
                    }
                } else {
                    // Pre-18 has no scroll-geometry source for List (the old
                    // preference trick measured the LazyVStack's frame, which
                    // List doesn't expose), so `bottomDistance` is NEVER
                    // written here — it is not "stuck at its last value", it
                    // is the initial 0, which used to re-pin every drag the
                    // moment it ended (#105). The scroll state knows it has
                    // no geometry and falls back to coarse signals instead:
                    // the bottom anchor row's appear/disappear (see
                    // `transcriptItems`), the drag gesture below, and on
                    // macOS 14 the wheel monitor — trackpad / mouse-wheel
                    // scrolling there produces no DragGesture at all.
                    #if os(macOS)
                        base.background(LegacyWheelUnpinner(scroll: scroll))
                    #else
                        base
                    #endif
                }
            }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { [scroll] _ in
                            scroll.dragBegan()
                        }
                        .onEnded { [scroll] _ in
                            scroll.dragEnded()
                        }
                )
                .overlay(alignment: .bottom) {
                    if !scroll.isPinnedToBottom {
                        jumpToLatestButton(proxy)
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: scroll.isPinnedToBottom)
                .onChange(of: controller.store.userEchoCounter) {
                    // The user's own message always snaps the view back down.
                    // This is its own signal (not derived from items.count):
                    // checking `items.last` missed the echo whenever the
                    // reply's first event landed in the same update cycle,
                    // leaving the view parked while the answer streamed in
                    // below the fold.
                    scroll.setPinned(true)
                    scrollToBottom(proxy, animated: true)
                }
                .onChange(of: controller.store.items.count) {
                    guard scroll.isPinnedToBottom else { return }
                    scrollToBottom(proxy, animated: true)
                }
                .onChange(of: lastItemFingerprint) {
                    guard scroll.isPinnedToBottom else { return }
                    scrollToBottom(proxy, animated: false)
                }
                // A turn folding shrinks the transcript: stay at the bottom,
                // without animation (rows are changing height).
                .onChange(of: controller.store.workFoldRevision) {
                    guard scroll.isPinnedToBottom else { return }
                    scrollToBottom(proxy, animated: false)
                }
                // So does flipping "Expand work logs" (every untouched fold
                // changes height at once).
                .onChange(of: expandWorkLogs) {
                    guard scroll.isPinnedToBottom else { return }
                    scrollToBottom(proxy, animated: false)
                }
                // Reading away from the bottom while a reply streams: freeze
                // the transcript (the controller buffers events) — mutating
                // the LazyVStack under a viewport parked over its estimated
                // span costs more than a frame per pass and hangs the device.
                .onChange(of: scroll.isPinnedToBottom) { _, pinned in
                    controller.setTranscriptHold(!pinned && controller.store.running)
                }
                .onChange(of: controller.store.running) { _, running in
                    controller.setTranscriptHold(running && !scroll.isPinnedToBottom)
                }
        }
    }

    @ViewBuilder
    private func transcriptItems(_ proxy: ScrollViewProxy) -> some View {
        Group {
            if let loadingMessage = controller.loadingMessage {
                ProgressView(loadingMessage)
                    .frame(maxWidth: .infinity)
                    .padding()
            }
            if let historyError = controller.historyError {
                VStack(spacing: 6) {
                    Text(historyError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    Button("Retry") {
                        loadOlderPreservingViewport(proxy) {
                            await controller.retryHistory()
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(controller.isLoading)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
            } else if controller.canLoadOlder {
                Button("Load earlier messages") {
                    loadOlderPreservingViewport(proxy) {
                        await controller.loadOlderMessages()
                    }
                }
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity)
            }
            if controller.store.forkMarkerPlacement == .top, let fork = controller.store.forkPoint {
                forkMarker(fork)
            }
            ForEach(controller.store.items) { item in
                if isWaitingInQueue(item) {
                    // Shown in the queue panel until its turn starts. The row
                    // stays in the list at zero height: removing and
                    // re-inserting it mid-list while the transcript pins to
                    // the bottom trips UICollectionView's scroll-target
                    // assertion.
                    Color.clear
                        .frame(height: 0)
                        .listRowInsets(EdgeInsets())
                        .accessibilityHidden(true)
                        .id(item.id)
                } else if let fold = workFold(for: item) {
                    foldedRow(item, fold)
                } else {
                    itemView(item)
                        .id(item.id)
                }
                if case .after(let anchor)? = controller.store.forkMarkerPlacement, anchor == item.id,
                    let fork = controller.store.forkPoint
                {
                    forkMarker(fork)
                }
            }
            if let generating = controller.store.generatingToolName {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Preparing \(generating)…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
            }
            if let error = controller.errorMessage {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }
            // Scroll anchor. On iOS 17 / macOS 14 also the coarse
            // "at the bottom" sentinel (#105): with no scroll geometry, this
            // last row being on screen is the only near-bottom signal. The
            // availability gate keeps it inert on the geometry path, where
            // the state would ignore it anyway once geometry arrives.
            Color.clear.frame(height: 1).id("bottom")
                .onAppear { [scroll] in
                    if #unavailable(iOS 18.0, macOS 15.0, visionOS 2.0) {
                        scroll.bottomSentinelVisibilityChanged(true)
                    }
                }
                .onDisappear { [scroll] in
                    if #unavailable(iOS 18.0, macOS 15.0, visionOS 2.0) {
                        scroll.bottomSentinelVisibilityChanged(false)
                    }
                }
        }
    }

    private func itemView(_ item: TranscriptItem) -> some View {
        TranscriptItemView(
            item: item,
            onRetryUser: { id in Task { await controller.retrySend(messageID: id) } },
            branch: branchState(for: item))
    }

    /// The reply's branch item as a plain value. `running` and the gating
    /// are read here, at the list level, not inside each bubble.
    private func branchState(for item: TranscriptItem) -> BranchMenuState {
        guard case .assistant(let message) = item else { return .hidden }
        return BranchMenuState(
            isAvailable: controller.sessionTools.isAvailable(.branch),
            running: controller.store.running, rowID: message.rowID)
    }

    /// The tap behind every reply's "Branch in new chat"; equal across body
    /// passes for the same chat, so setting it doesn't redraw the bubbles.
    private var branchAction: BranchAction {
        BranchAction(chatID: controller.id) { [controller] rowID in
            guard let sessionID = controller.branchSessionID else { return }
            startBranch(
                BranchRequest(
                    sessionID: sessionID, throughRowID: rowID, profile: controller.branchProfile,
                    replacesOpenChat: true))
        }
    }

    /// A clip chip's tap: opens the player sheet. Equal across body passes
    /// for the same chat, like `branchAction`.
    private var playClip: PlayClipAction {
        PlayClipAction(chatID: controller.id) { attachment in
            playingClip = attachment
        }
    }

    /// The "Branched from …" divider: an ordinary row, keyed by the branch.
    private func forkMarker(_ fork: ForkPoint) -> some View {
        ForkMarkerRow(parentTitle: fork.parentTitle, parentID: fork.parentID)
            .id(ForkMarker.rowID(sessionID: fork.sessionID))
    }

    /// The fork marker's parent-title tap; equal across body passes for the
    /// same chat, like `branchAction`.
    private var openForkParent: OpenForkParentAction {
        OpenForkParentAction(chatID: controller.id) { [model, navigation, controller] parentID in
            if let parent = model.sessionSummary(for: parentID, profile: controller.branchProfile) {
                navigation.route = .session(parent)
            }
        }
    }

    private func startBranch(_ request: BranchRequest) {
        Task {
            if case .failed(let message) = await model.branch(request, in: navigation) {
                branchFailure = BranchFailure(request: request, message: message)
            }
        }
    }

    private func workFold(for item: TranscriptItem) -> WorkFold? {
        controller.store.workFoldByItem[item.id].flatMap { controller.store.workFolds[$0] }
    }

    /// A folded item: its fold's summary row in the first item's place, the
    /// item itself only while expanded. Collapsed items stay in the list at
    /// zero height, like waiting echoes: removing rows mid-list while the
    /// transcript pins trips UICollectionView's scroll-target assertion.
    @ViewBuilder
    private func foldedRow(_ item: TranscriptItem, _ fold: WorkFold) -> some View {
        let expanded = controller.workLogs.isExpanded(fold.id, expandAll: expandWorkLogs)
        if item.id == fold.firstItemID {
            VStack(alignment: .leading, spacing: 8) {
                WorkLogRow(fold: fold, expanded: expanded) { toggleWorkLog(fold) }
                if expanded { itemView(item) }
            }
            .id(item.id)
        } else if expanded {
            itemView(item)
                .id(item.id)
        } else {
            Color.clear
                .frame(height: 0)
                .listRowInsets(EdgeInsets())
                .accessibilityHidden(true)
                .id(item.id)
        }
    }

    /// No animation: a row-height animation inside the List strands its
    /// scroll position.
    ///
    /// Expanding releases the pin: the log grows below the tapped row and
    /// the view stays put, so the reader is no longer at the bottom, but
    /// growth never unpins on its own (`TranscriptScrollState.update`) and
    /// the next append would yank them away from the log. If the content
    /// still ends on screen, the next geometry reading re-pins; without
    /// geometry the pin holds unless the bottom sentinel leaves
    /// (`TranscriptScrollState.workLogExpanded`).
    private func toggleWorkLog(_ fold: WorkFold) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            controller.workLogs.toggle(fold.id, expandAll: expandWorkLogs)
            if controller.workLogs.isExpanded(fold.id, expandAll: expandWorkLogs) {
                scroll.workLogExpanded()
            }
        }
    }

    /// Defer the actual scroll by one display frame so all onChange firings
    /// within that frame collapse into a single scrollTo. Streaming lands
    /// several deltas per frame across separate runloop turns, so a plain
    /// next-turn Task hop is NOT enough — it can execute between two deltas
    /// of the same frame and scroll twice.
    ///
    /// Note this does NOT silence the "onChange(of: Int) action tried to
    /// update multiple times per frame" / "<OnScrollGeometryChange Modifier>
    /// tried to update…" console lines: those fire (once per process) purely
    /// because the OBSERVED VALUES change more than once per frame — verified
    /// empirically with completely empty action bodies. They are framework
    /// diagnostics inherent to streaming + scrolling, not app bugs.
    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        // Coalesce: the first request in the window schedules the scroll,
        // later ones can only downgrade it to non-animated (a fold settling
        // in the same frame as an append must not get an animated hop,
        // whichever onChange fires first).
        guard scroll.requestScroll(animated: animated) else { return }
        // Suppress geometry-driven unpinning for the whole deferral window:
        // between pinning and the deferred scrollTo, the next scroll-geometry
        // callback still reports the OLD far-from-bottom distance, and that
        // reading used to unpin and abort the queued scroll — the send-snap
        // and hydration-snap never ran at all when the reader was >80pt up
        // (the "transcript freezes when I send while scrolled up" report).
        // A real user drag still wins instantly via the drag gesture.
        scroll.isAutoScrolling = true
        Task { @MainActor [scroll] in
            try? await Task.sleep(for: .milliseconds(16))
            let animated = scroll.takeQueuedScroll()
            guard scroll.isPinnedToBottom else {
                scroll.isAutoScrolling = false
                return
            }
            // Long animated hops overshoot LazyVStack's estimated layout and
            // strand the viewport in blank space — only animate near-bottom.
            if animated, scroll.bottomDistance < 600 {
                withAnimation {
                    proxy.scrollTo("bottom", anchor: .bottom)
                } completion: {
                    settleToBottom(proxy)
                }
            } else {
                proxy.scrollTo("bottom", anchor: .bottom)
                settleToBottom(proxy)
            }
        }
    }

    /// One `scrollTo` across a long un-laid-out LazyVStack lands SHORT of the
    /// bottom (the lazy layout only estimates the un-rendered span — verified
    /// on iOS 26.5, where a ~20k-pt jump strands hundreds of points up). Keep
    /// re-issuing instant hops until the geometry actually reads "at bottom",
    /// bounded so a pathological layout can't loop forever. Landing clears
    /// `isAutoScrolling` (via the repin branch of `update`), which ends the
    /// chain; a user drag cancels it the same way.
    private func settleToBottom(_ proxy: ScrollViewProxy) {
        guard !scroll.settleActive else { return }
        scroll.settleActive = true
        Task { @MainActor [scroll] in
            defer { scroll.settleActive = false }
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(32))
                guard scroll.isPinnedToBottom, scroll.isAutoScrolling,
                    scroll.bottomDistance >= TranscriptScrollState.repinDistance
                else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    /// Prepending older history shifts every offset in the LazyVStack and
    /// the viewport lands somewhere unrelated (#18). Capture the current top
    /// item, run the prepend, then pin that item back to the top —
    /// non-animated, since animated hops across a long LazyVStack strand the
    /// viewport in un-laid-out space.
    private func loadOlderPreservingViewport(
        _ proxy: ScrollViewProxy, _ load: @escaping () async -> Void
    ) {
        guard !controller.isLoading else { return }
        let anchorID = controller.store.items.first?.id
        let countBefore = controller.store.items.count
        Task {
            await load()
            guard let anchorID, controller.store.items.count > countBefore else { return }
            // Let the prepend commit its layout pass before re-anchoring.
            await Task.yield()
            proxy.scrollTo(anchorID, anchor: .top)
        }
    }

    private func jumpToLatestButton(_ proxy: ScrollViewProxy) -> some View {
        Button {
            // Suppress the stale "far from bottom" geometry reading that can
            // arrive while the lazy layout settles after the jump; update()
            // clears the flag once a near-bottom reading lands.
            scroll.isAutoScrolling = true
            scroll.setPinned(true)
            // Deliberately NOT animated: an animated scrollTo across a long
            // LazyVStack overshoots the lazy layout estimate and strands the
            // viewport in un-laid-out blank space (reproduced on iOS 26).
            proxy.scrollTo("bottom", anchor: .bottom)
            // A single instant hop across a long lazy span lands short —
            // keep hopping until the geometry confirms the bottom.
            settleToBottom(proxy)
        } label: {
            Image(systemName: "arrow.down")
                .font(.system(size: 15, weight: .semibold))
                .padding(10)
                .background(.regularMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 8)
        .transition(.opacity.combined(with: .scale(scale: 0.8)))
        .accessibilityLabel("Jump to latest")
    }

    /// Cheap change signal for streaming updates to the final item.
    private var lastItemFingerprint: Int {
        switch controller.store.items.last {
        case .assistant(let message):
            return message.text.count &+ message.reasoning.count
        case .tool(let tool):
            return (tool.summary?.count ?? 0) &+ (tool.isRunning ? 1 : 0)
        default:
            return 0
        }
    }

    /// This device's prompt still waiting in the shared queue: the queue
    /// panel shows it until its turn starts.
    private func isWaitingInQueue(_ item: TranscriptItem) -> Bool {
        guard case .user(let message) = item, !controller.store.queue.isEmpty else { return false }
        return controller.store.waitingRow(forEcho: message.id) != nil
    }

    @ViewBuilder
    private var promptCards: some View {
        if let approval = controller.store.pendingApproval {
            ApprovalCard(controller: controller, request: approval)
                .padding(.horizontal)
                .padding(.bottom, 4)
                // Size the card before the transcript List: otherwise both are
                // flexible and the List takes about half the space, cutting the
                // card's choices off below the fold.
                .layoutPriority(1)
        }
        if let connection = controller.store.pendingConnection {
            ConnectionCard(controller: controller, request: connection)
                .padding(.horizontal)
                .padding(.bottom, 4)
        }
    }

    /// Hover affordance for an in-flight image drag.
    ///
    /// It earns its keep twice. Besides saying where to let go, it is
    /// HIT-TESTABLE and covers the message field, so once a drag has entered
    /// any non-field pixel of the window the field editor never sees the drop
    /// — without it, AppKit's built-in NSTextField file-URL handling wins
    /// inside the field's bounds and inserts the file PATH as plain text.
    ///
    /// RESIDUAL (macOS, accepted): a drag that enters the window *directly*
    /// over the message field drops into the field editor before this overlay
    /// can appear, and still inserts the path as text. AppKit's dragging
    /// destination on the field editor is not reachable from SwiftUI; closing
    /// that hole needs an NSViewRepresentable text view.
    @ViewBuilder
    private var dropTarget: some View {
        if isDropTargeted {
            ZStack {
                Rectangle()
                    .fill(.background.opacity(0.7))
                Label("Drop files to attach", systemImage: "doc.badge.plus")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(
                        .tint, style: StrokeStyle(lineWidth: 2, dash: [8, 6])
                    )
                    .padding(8)
            )
            .transition(.opacity)
            .accessibilityLabel("Drop files to attach")
        }
    }

    @ToolbarContentBuilder
    private var headerChips: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                if controller.store.running {
                    ProgressView().controlSize(.small)
                }
                if let model = controller.store.model {
                    Button {
                        settingsShown = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(model)
                            if let effort = controller.store.reasoningEffort {
                                Text(effort).foregroundStyle(.secondary)
                            }
                            if controller.store.yolo == true {
                                Image(systemName: "bolt.fill").foregroundStyle(.orange)
                            }
                        }
                        .font(.caption)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Model, reasoning and approvals for this chat")
                    .accessibilityLabel("Session settings, model \(model)")
                }
                if let usage = controller.store.sessionUsage, usage.totalTokens > 0 {
                    // The `session.usage` ticker refreshes this live during
                    // the turn; context fill beats a raw token count when the
                    // backend reports one.
                    Text(
                        usage.contextPercent.map { "\($0)% ctx" }
                            ?? "\(usage.totalTokens.formatted()) tok"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(usageDetail(usage))
                }
                if let deadline = controller.store.cacheWarmUntil {
                    PromptCachePill(deadline: deadline)
                }
                Menu {
                    // A canonical Bot Chat's title is its registry identity —
                    // renaming it would sever the bot's forever-chat, so the
                    // affordance disappears there (the controller also guards
                    // the write itself). Bot chats get Routines instead.
                    if !controller.isCanonicalBotChat {
                        Button("Rename Session…") {
                            renameText = controller.store.title ?? ""
                            renameShown = true
                        }
                    }
                    Button("Session Settings…") { settingsShown = true }
                    if botContext != nil {
                        Button("Routines…") { routinesShown = true }
                    }
                    if let profile = controller.store.profileName {
                        Text("Profile: \(profile)")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    private func usageDetail(_ usage: TurnUsage) -> String {
        var parts = [
            "\(usage.calls) calls · \(usage.inputTokens.formatted()) in · \(usage.outputTokens.formatted()) out"
        ]
        if let used = usage.contextUsed, let max = usage.contextMax {
            parts.append("context \(used.formatted()) / \(max.formatted())")
        }
        return parts.joined(separator: " · ")
    }
}

/// "🔥 4m" while the prompt cache is warm, "❄ Cold" after, beside the
/// context chip; hidden while the window is unknown. Re-renders only at the
/// deadline's own minute boundaries (no per-second state).
private struct PromptCachePill: View {
    let deadline: Date
    @State private var detailShown = false

    var body: some View {
        // `now` first: `.explicit` with no entry at or before the present may
        // render its first (future) entry immediately, a minute low.
        let now = Date.now
        TimelineView(.explicit([now] + PromptCacheClock.changeDates(until: deadline, from: now))) { context in
            let phase = PromptCacheClock.phase(until: deadline, now: context.date) ?? .cold
            let detail = PromptCacheClock.detail(phase) {
                $0.formatted(date: .omitted, time: .shortened)
            }
            Button {
                detailShown = true
            } label: {
                switch phase {
                case .live(let until):
                    Label(PromptCacheClock.timeLeft(until: until, now: context.date), systemImage: "flame")
                        .foregroundStyle(.green)
                case .cold:
                    Label("Cold", systemImage: "snowflake")
                        .foregroundStyle(.orange)
                }
            }
            .buttonStyle(.plain)
            .font(.caption)
            .labelStyle(.titleAndIcon)
            .help(detail)
            .accessibilityLabel(detail)
            .popover(isPresented: $detailShown) {
                Text(detail)
                    .font(.callout)
                    .padding()
                    .presentationCompactAdaptation(.popover)
            }
        }
    }
}

// MARK: - Composer

// ComposerAttachments lives in Mercury/ComposerAttachments.swift and
// ImagePasteboardReader in Mercury/ImagePasteboardReader.swift (both kept out
// of ChatView.swift so MercuryTests can compile them without SwiftUI).

private struct ComposerView: View {
    @Bindable var controller: ChatController
    @Binding var text: String
    /// Owned by `ChatContentView` so window-wide drops can reach it (#3).
    @Bindable var attachments: ComposerAttachments
    @FocusState private var focused: Bool
    @State private var showingFileImporter = false
    /// `complete.slash` rows for the `/` token being typed.
    @State private var slashCompletions: SlashCompletions?
    #if os(iOS) || os(visionOS)
        @State private var photoSelection: [PhotosPickerItem] = []
        @State private var showingPhotoPicker = false
    #endif

    /// Preparation is asynchronous (#2), so Send has to WAIT for it: sending
    /// mid-preparation submitted the caption alone and left the image in the
    /// tray for the next message. The button showing disabled for the
    /// fraction of a second an encode takes is the intended behaviour.
    private var canSend: Bool {
        (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.items.isEmpty) && !attachments.isBusyPreparing
    }

    var body: some View {
        VStack(spacing: 6) {
            if let attachmentError = attachments.error {
                Text(attachmentError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !attachments.items.isEmpty {
                AttachmentTray(attachments: $attachments.items)
            }
            if let slashCompletions, !slashCompletions.items.isEmpty {
                SlashSuggestions(completions: slashCompletions) { completion in
                    text = slashCompletions.applying(completion, to: text)
                    self.slashCompletions = nil
                    focused = true
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                attachMenu
                TextField(
                    controller.store.running ? "Queue a message…" : "Message",
                    text: $text, axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(send)
                #if os(macOS)
                    .onKeyPress(.return, phases: .down) { press in
                        // ⌘⏎ / plain ⏎ sends; ⇧⏎ inserts a newline.
                        if press.modifiers.contains(.shift) { return .ignored }
                        send()
                        return .handled
                    }
                    // ⌘V is a MENU key equivalent (#4): AppKit offers it to
                    // Edit ▸ Paste in `NSApp.sendEvent` before the key event
                    // ever reaches the responder chain, so `.onKeyPress` is
                    // too late. A Finder ⌘C carries the filename as
                    // `public.utf8-plain-text`, which makes the field editor
                    // a valid `paste:` target — the menu fires, the filename
                    // is inserted, and the reader never runs. (A screenshot
                    // carries no text, the menu item validates disabled, and
                    // `.onKeyPress` used to see the event — which is why only
                    // the FILE case broke.) `performKeyEquivalent` on a view
                    // in the key window's hierarchy runs BEFORE the menu, so
                    // the catcher gets first refusal; it declines whenever
                    // the pasteboard held nothing attachable and the normal
                    // text paste proceeds untouched.
                    .background(
                        PasteKeyCatcher(isActive: focused) { attachments.pasteAttachments() })
                #endif

                if controller.store.running {
                    Button {
                        Task { await controller.interrupt() }
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.title2)
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Stop the current turn (⌘.)")
                }

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
            }
        }
        .padding(10)
        .background(.bar)
        // Ask while a single-line `/` command is being typed; the task id
        // restarts (and cancels) the lookup on every keystroke, and the
        // short sleep debounces it.
        .task(id: slashQuery) {
            guard let query = slashQuery else {
                slashCompletions = nil
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let result = await controller.slashCompletions(for: query)
            guard !Task.isCancelled else { return }
            slashCompletions = result
        }
        #if os(macOS)
            // Secondary path only: this fires for Edit ▸ Paste when focus is
            // NOT in the message field (e.g. on the send button). The common
            // case — focus in the field — is handled by `PasteKeyCatcher`
            // above, which consumes the key equivalent before the menu.
            .onPasteCommand(of: [.fileURL, .image]) { providers in
                // Any file, not just images — `loadProviders` classifies by
                // kind. Deliberately not `[.item]`: that would swallow plain
                // text pastes that belong in the message field.
                attachments.loadProviders(providers)
            }
        #endif
        // Drops are handled window-wide by ChatContentView, not here — the
        // composer is a thin strip and dropping onto the transcript is what
        // people actually do.
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            // One importer result = one batch: clear the previous error line
            // once here, never per successful item, and reserve the whole
            // batch before the first read starts.
            attachments.beginBatch()
            let granted = attachments.reserveSlots(urls.count)
            guard granted > 0 else { return }
            // Sequential await: reads and encodes run off the MainActor but
            // the tray still fills in the order the user picked.
            Task {
                for url in urls.prefix(granted) {
                    await attachments.addReserved(contentsOf: url)
                }
            }
        }
        #if os(iOS) || os(visionOS)
            // Presented from the composer, not from inside the attach menu —
            // PhotosPicker runs out of process, so no usage description needed.
            .photosPicker(
                isPresented: $showingPhotoPicker, selection: $photoSelection,
                // Only as many as the tray can still hold — in-flight
                // preparations included — so the picker can't hand back items
                // that `add` will silently reject. Never 0: that means
                // "unlimited" to PhotosPicker; the menu item is disabled at
                // cap instead.
                maxSelectionCount: max(1, attachments.availableSlots),
                matching: .images
            )
            .onChange(of: photoSelection) { _, items in
                guard !items.isEmpty else { return }
                photoSelection = []
                attachments.beginBatch()
                // Reserved BEFORE the first `loadTransferable`: fetching an
                // iCloud photo takes seconds, and leaving that window
                // unaccounted for re-opens the send race — the caption would
                // go out alone and the photo land in the next message.
                let granted = attachments.reserveSlots(items.count)
                guard granted > 0 else { return }
                Task {
                    for item in items.prefix(granted) {
                        // The reservation is this item's until `addReserved`
                        // takes ownership of it; every other way out of the
                        // iteration — nil transferable, a throw, cancellation
                        // — releases it here.
                        var handedOff = false
                        defer { if !handedOff { attachments.endPreparation() } }
                        // A picked item can still fail to load (an iCloud
                        // photo that never downloaded, a corrupt asset) —
                        // silence there looks like the picker did nothing.
                        do {
                            guard let data = try await item.loadTransferable(type: Data.self)
                            else {
                                attachments.error = "Couldn't load photo."
                                continue
                            }
                            handedOff = true
                            await attachments.addReserved(data: data, name: nil)
                        } catch {
                            attachments.error = "Couldn't load photo."
                        }
                    }
                }
            }
        #endif
    }

    @ViewBuilder private var attachMenu: some View {
        Menu {
            #if os(iOS) || os(visionOS)
                // A `PhotosPicker` placed inside a `Menu` never presents: its
                // presentation anchor dies with the menu dismissal. Flip a flag
                // and let the composer's `.photosPicker` modifier present it.
                Button {
                    showingPhotoPicker = true
                } label: {
                    Label("Photo Library", systemImage: "photo.on.rectangle")
                }
                // The picker needs a selection budget of at least 1; at cap —
                // in-flight preparations counted — there is none, so don't
                // offer it. (The other paths funnel through `add`'s cap check
                // and surface its error line.)
                .disabled(attachments.availableSlots <= 0)
                Button {
                    let images = (UIPasteboard.general.images ?? []).compactMap {
                        $0.jpegData(compressionQuality: 0.9)
                    }
                    guard !images.isEmpty else { return }
                    attachments.beginBatch()
                    let granted = attachments.reserveSlots(images.count)
                    guard granted > 0 else { return }
                    Task {
                        for data in images.prefix(granted) {
                            await attachments.addReserved(data: data, name: nil)
                        }
                    }
                } label: {
                    Label("Paste Image", systemImage: "doc.on.clipboard")
                }
            #endif
            Button {
                showingFileImporter = true
            } label: {
                Label("Choose File…", systemImage: "folder")
            }
        } label: {
            Image(systemName: "plus.circle")
                .font(.title2)
        }
        .buttonStyle(.borderless)
        .help("Attach files")
    }

    /// The composer text while it is a one-line slash command, else nil.
    private var slashQuery: String? {
        guard text.hasPrefix("/"), !text.contains("\n"), text.count <= 80 else { return nil }
        return text
    }

    private func send() {
        slashCompletions = nil
        let message = text
        let outgoing = attachments.items
        // Same gate as `canSend` — ⌘⏎ and ⏎ reach `send()` directly.
        guard !attachments.isBusyPreparing,
            !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !outgoing.isEmpty
        else { return }
        text = ""
        attachments.clear()
        Task {
            // The keyboard can commit pending marked/autocorrect text OVER a
            // synchronous clear, resurrecting the sent message in the field
            // (#4). Re-clear once that commit has settled — but only when
            // the field still holds exactly what was sent, so a fast next
            // message is never wiped.
            await Task.yield()
            if text == message { text = "" }
            await controller.submit(message, attachments: outgoing)
        }
    }
}

#if os(macOS)
    /// macOS 14 only (#105): trackpad / mouse-wheel scrolling produces no
    /// DragGesture, and without scroll geometry (macOS 15+) nothing else can
    /// tell the pin that the user scrolled away — streaming kept yanking the
    /// reader back to the bottom. This invisible view sits behind the
    /// transcript List and watches scroll-wheel events through a local
    /// monitor, acting only on events that land inside its own frame in its
    /// own window and move toward older content (positive `scrollingDeltaY`
    /// is "reveal what's above" under both scroll-direction settings). It
    /// never re-pins: that stays with the bottom sentinel and the explicit
    /// paths. Installed only on the pre-geometry branch, so macOS 15+ never
    /// sees it.
    private struct LegacyWheelUnpinner: NSViewRepresentable {
        let scroll: TranscriptScrollState

        final class View: NSView {
            var scroll: TranscriptScrollState?
            private var monitor: Any?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                guard window != nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
                    [weak self] event in
                    MainActor.assumeIsolated { self?.observe(event) }
                    return event  // observe only; the List still scrolls
                }
            }

            private func observe(_ event: NSEvent) {
                guard event.scrollingDeltaY > 0,
                    let window, event.window === window,
                    bounds.contains(convert(event.locationInWindow, from: nil))
                else { return }
                scroll?.userScrolledTowardOlder()
            }

            // Hit-testing transparent: a background must never eat clicks.
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }

        func makeNSView(context: Context) -> View {
            let view = View()
            view.scroll = scroll
            return view
        }

        func updateNSView(_ view: View, context: Context) {
            view.scroll = scroll
        }

        static func dismantleNSView(_ view: View, coordinator: ()) {
            view.scroll = nil
        }
    }

    /// Gives the composer first refusal on ⌘V, ahead of Edit ▸ Paste.
    ///
    /// `NSWindow` offers a key equivalent to its content view hierarchy
    /// before the main menu sees it, so an otherwise invisible view in the
    /// composer's background is the only place a SwiftUI `TextField` can beat
    /// its own field editor to the paste. Scoped to the window (unlike an
    /// `NSEvent` local monitor, which is app-wide) and gated on focus, so a
    /// ⌘V anywhere else in Mercury is untouched. Out of the IME marked-text
    /// path the old `onKeyPress` comment worried about: only a
    /// command-modified key equivalent ever reaches it.
    private struct PasteKeyCatcher: NSViewRepresentable {
        /// Only while the message field holds focus — otherwise the paste
        /// belongs to whatever else is first responder, and Edit ▸ Paste
        /// still reaches the composer's `.onPasteCommand`.
        var isActive: Bool
        /// True when the paste was consumed as an attachment.
        var handlePaste: @MainActor () -> Bool

        final class View: NSView {
            var isActive = false
            var handlePaste: (@MainActor () -> Bool)?

            override func performKeyEquivalent(with event: NSEvent) -> Bool {
                guard isActive,
                    event.modifierFlags.contains(.command),
                    !event.modifierFlags.contains(.option),
                    !event.modifierFlags.contains(.control),
                    event.charactersIgnoringModifiers == "v"
                else { return false }
                return handlePaste?() ?? false
            }
        }

        func makeNSView(context: Context) -> View {
            let view = View()
            view.isActive = isActive
            view.handlePaste = handlePaste
            return view
        }

        func updateNSView(_ view: View, context: Context) {
            view.isActive = isActive
            view.handlePaste = handlePaste
        }
    }
#endif

/// Horizontal strip of staged attachments with per-item remove.
/// The completion list above the composer while a `/` command is typed.
private struct SlashSuggestions: View {
    let completions: SlashCompletions
    let pick: (SlashCompletion) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(completions.items.prefix(30)) { completion in
                    Button {
                        pick(completion)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(completion.display)
                                .font(.callout.monospaced())
                            if !completion.meta.isEmpty {
                                Text(completion.meta)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider()
                }
            }
        }
        .frame(maxHeight: 220)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }
}

private struct AttachmentTray: View {
    @Binding var attachments: [PendingAttachment]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if attachment.kind == .image {
                                AttachmentThumbnail(data: attachment.thumbnail ?? attachment.data)
                            } else {
                                // PDFs and plain files stage without thumbnail
                                // bytes — a kind icon over the name instead.
                                VStack(spacing: 4) {
                                    Image(systemName: attachment.kind.chipIcon)
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                                    Text(attachment.filename)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .padding(.horizontal, 4)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.quaternary)
                            }
                        }
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(.quaternary))
                        Button {
                            attachments.removeAll { $0.id == attachment.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .buttonStyle(.borderless)
                        .padding(2)
                        .accessibilityLabel("Remove \(attachment.filename)")
                    }
                }
            }
        }
        .frame(height: 68)
    }
}

/// Renders encoded image bytes; falls back to an icon when undecodable.
struct AttachmentThumbnail: View {
    let data: Data

    var body: some View {
        #if os(macOS)
            if let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFill()
            } else { fallback }
        #else
            if let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else { fallback }
        #endif
    }

    private var fallback: some View {
        Image(systemName: "photo")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary)
    }
}

// MARK: - Approval card

private struct ApprovalCard: View {
    let controller: ChatController
    let request: ApprovalRequest
    @State private var isSubmitting = false
    @State private var showsFullCommand = false
    /// About six rows of callout monospaced text, tracking Dynamic Type.
    @ScaledMetric(relativeTo: .callout) private var scaledCommandHeight: CGFloat = 130
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Capped so the choices stay on screen at accessibility text sizes.
    private var collapsedCommandHeight: CGFloat { min(scaledCommandHeight, 200) }

    /// At accessibility sizes the four choices can't share one row: an HStack
    /// squeezes them into one-letter-wide columns.
    private var choiceLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Only the details scroll when the card outgrows its space (keyboard
            // up, large text, small phone): the choices below stay pinned and
            // visible, so approving never needs a scroll first.
            ViewThatFits(in: .vertical) {
                details
                ScrollView(.vertical) { details }
                    .scrollBounceBehavior(.basedOnSize)
            }
            choices
        }
        .padding(12)
        .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.yellow.opacity(0.5)))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            ApprovalKindDetails(request: request)
            if let command = request.command {
                commandView(command)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var choices: some View {
        choiceLayout {
            ForEach(request.choices, id: \.self) { choice in
                Button(choiceLabel(choice), role: choice == "deny" ? .destructive : nil) {
                    guard !isSubmitting else { return }
                    isSubmitting = true
                    Task {
                        await controller.respondApproval(request, choice: choice)
                        isSubmitting = false
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isSubmitting)
            }
        }
        // Never let the fixed-height command box squeeze the choices into
        // truncated one-line labels ("Alway…").
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The whole command is always reachable before a choice is made (#103):
    /// a short one renders in full; a long one scrolls inside a bounded box
    /// (the card is pinned above the composer, so it can't grow unbounded),
    /// says how long it is, and can expand to a taller box.
    @ViewBuilder
    private func commandView(_ command: String) -> some View {
        let preview = ApprovalCommandPreview(command: command)
        let text = Text(command)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        if preview.needsExpansion {
            ScrollView(.vertical) { text }
                .scrollIndicators(.visible)
                // Fixed, not max, heights: the transcript List above is also
                // flexible, and a max-only frame loses most of the space to
                // it, so expanding barely grew the box on iPhone.
                .frame(height: showsFullCommand ? max(320, collapsedCommandHeight) : collapsedCommandHeight)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            ViewThatFits(in: .horizontal) {
                HStack {
                    commandLengthNote(preview)
                    Spacer()
                    fullCommandToggle
                }
                VStack(alignment: .leading, spacing: 4) {
                    commandLengthNote(preview)
                    fullCommandToggle
                }
            }
        } else {
            text.background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func commandLengthNote(_ preview: ApprovalCommandPreview) -> some View {
        Text(preview.lineCount == 1
            ? "Long command — scroll to review all of it"
            : "\(preview.lineCount) lines — scroll to review all of them")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var fullCommandToggle: some View {
        Button(showsFullCommand ? "Show Less" : "Show Full Command") {
            showsFullCommand.toggle()
        }
        .font(.caption)
        .buttonStyle(.borderless)
    }

    private func choiceLabel(_ choice: String) -> String {
        ApprovalChoiceCopy.label(for: choice, kind: request.kind)
    }
}

/// The kind-specific header, path / level / host, description and risk of an
/// approval, shared by the chat card and the Voice sheet so both show what
/// "Always allow" covers before it is granted. The command is left to the
/// caller, which lays it out for its own surface.
struct ApprovalKindDetails: View {
    let request: ApprovalRequest
    var headlineFont: Font = .headline

    var body: some View {
        switch request.kind {
        case .command:
            Label("Approval needed", systemImage: "exclamationmark.shield")
                .font(headlineFont)
        case .access(let path, let readWrite):
            Label("Folder access", systemImage: "folder")
                .font(headlineFont)
            Text(path)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            Text(ApprovalChoiceCopy.accessLevel(readWrite: readWrite))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .network(let host, let label):
            Label("Network access", systemImage: "globe")
                .font(headlineFont)
            Text(label ?? host)
                .font(.callout)
            if label != nil {
                Text(host)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        if let description = request.description, !description.isEmpty {
            Text(description)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        if let risk = request.risk, !risk.isEmpty {
            Text(risk)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Connection card

/// A connection operation (install / enable / authorize an MCP server,
/// connect a connector, a catalog plugin or skill) blocks the agent on this
/// consent card until it settles or times out. Mercury Chat can't run those
/// flows in-app yet, so the card explains the request and offers Skip, which
/// unblocks the agent at once and tells it to continue without them.
private struct ConnectionCard: View {
    let controller: ChatController
    let request: ConnectionRequest
    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "puzzlepiece.extension")
                .font(.headline)
            ForEach(request.targets) { target in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(verb(target.action)) \(target.kind) “\(target.name)”")
                        .font(.callout)
                    if let note = target.instructions ?? target.detail, !note.isEmpty {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text(hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("Skip", role: .destructive) {
                guard !isSubmitting else { return }
                isSubmitting = true
                Task {
                    _ = await controller.skipConnection(request)
                    isSubmitting = false
                }
            }
            .buttonStyle(.bordered)
            .disabled(isSubmitting)
        }
        .padding(12)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.blue.opacity(0.35)))
    }

    private var title: String {
        request.targets.count == 1 ? "The agent asks to set up a connection" : "The agent asks to set up connections"
    }

    private func verb(_ action: String) -> String {
        switch action {
        case "authorize": return "Authorize"
        case "connect": return "Connect"
        case "enable": return "Enable"
        case "reconnect": return "Reconnect"
        default: return "Install"
        }
    }

    /// A terminal command only where there is a known one (MCP servers);
    /// everything else points at the desktop app.
    private var hint: String {
        let mcp = request.targets.filter { $0.kind == "mcp" }
        if mcp.count == request.targets.count, let first = mcp.first {
            let command = first.action == "authorize" ? "login" : first.action
            return "Mercury Chat can't run connection setup yet. To add it, run `hermes mcp \(command) \(first.name)` in a terminal — or skip and the agent will continue without it."
        }
        return "Mercury Chat can't run connection setup yet. Set it up from Hermes Desktop — or skip and the agent will continue without it."
    }
}

// MARK: - Clarify / sudo / secret sheets

private struct ClarifySheet: View {
    let controller: ChatController
    let request: ClarifyRequest
    @Environment(\.dismiss) private var dismiss
    @State private var freeText = ""
    @State private var selected: Set<String> = []
    @State private var submitError: String?
    @State private var isSubmitting = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(request.question).font(.body)
                }
                SubmitErrorSection(error: submitError)
                if !request.choices.isEmpty {
                    Section {
                        ForEach(request.choices, id: \.self) { choice in
                            Button {
                                if request.multiSelect {
                                    if !selected.insert(choice).inserted {
                                        selected.remove(choice)
                                    }
                                } else {
                                    respond(choice)
                                }
                            } label: {
                                HStack {
                                    Text(choice).foregroundStyle(.primary)
                                    Spacer()
                                    if selected.contains(choice) {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
                Section {
                    TextField("Or answer in your own words", text: $freeText, axis: .vertical)
                        .lineLimit(1...4)
                }
            }
            .disabled(isSubmitting)
            .navigationTitle("Question")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Skip") { respond("") }
                        .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Answer") {
                        respond(
                            request.multiSelect && !selected.isEmpty
                                ? selected.sorted().joined(separator: ", ")
                                : freeText)
                    }
                    .disabled(isSubmitting || (freeText.isEmpty && selected.isEmpty))
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 420, minHeight: 320)
        #endif
    }

    private func respond(_ answer: String) {
        guard !isSubmitting else { return }
        isSubmitting = true
        submitError = nil
        Task {
            let outcome = await controller.respondClarify(
                requestID: request.requestID, answer: answer)
            isSubmitting = false
            switch outcome {
            case .delivered, .expired:
                // Expired closes too: the request is gone server-side and
                // the controller posted a visible expiry notice. A newer
                // clarify may have replaced this one mid-RPC — the sheet is
                // now presenting it, so dismiss only when nothing is pending.
                if controller.store.pendingClarify == nil { dismiss() }
            case .failed:
                submitError = controller.errorMessage
                    ?? "The answer didn't reach the server — try again."
            }
        }
    }
}

/// Batch clarify (v0.20.5+): one `clarify.request` carrying several
/// questions. Answers lock per question via `clarify.respond {request_id,
/// question_id, answer}`; the batch resolves when the last one locks, so
/// this sheet collects everything and submits sequentially on confirm.
/// "Skip All" cancels the batch with one no-question_id respond.
private struct BatchClarifySheet: View {
    let controller: ChatController
    let request: ClarifyRequest
    @Environment(\.dismiss) private var dismiss
    @State private var freeText: [String: String] = [:]
    @State private var selected: [String: Set<String>] = [:]
    @State private var submitError: String?
    @State private var isSubmitting = false

    var body: some View {
        NavigationStack {
            Form {
                SubmitErrorSection(error: submitError)
                ForEach(request.questions) { question in
                    Section(question.question) {
                        ForEach(question.choices, id: \.self) { choice in
                            Button {
                                toggle(choice, for: question)
                            } label: {
                                HStack {
                                    Text(choice).foregroundStyle(.primary)
                                    Spacer()
                                    if selected[question.qid, default: []].contains(choice) {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                        TextField(
                            question.choices.isEmpty
                                ? "Your answer" : "Or answer in your own words",
                            text: bindingForFreeText(question.qid), axis: .vertical
                        )
                        .lineLimit(1...3)
                    }
                }
            }
            .disabled(isSubmitting)
            .navigationTitle("Questions (\(request.questions.count))")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Skip All") { skipAll() }
                        .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Answer") { submitAll() }
                        .disabled(isSubmitting)
                }
            }
            .onAppear {
                // A reconnect re-presents the card with any answers the
                // server already locked — prefill so they stay editable.
                for (qid, answer) in request.lockedAnswers where !answer.isEmpty {
                    if freeText[qid] == nil { freeText[qid] = answer }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 460, minHeight: 380)
        #endif
    }

    private func bindingForFreeText(_ qid: String) -> Binding<String> {
        Binding(
            get: { freeText[qid] ?? "" },
            set: { freeText[qid] = $0 })
    }

    private func toggle(_ choice: String, for question: ClarifyRequest.Question) {
        var picks = selected[question.qid, default: []]
        if question.multiSelect {
            if !picks.insert(choice).inserted { picks.remove(choice) }
        } else {
            picks = picks.contains(choice) ? [] : [choice]
        }
        selected[question.qid] = picks
    }

    private func composedAnswer(_ question: ClarifyRequest.Question) -> String {
        let picks = selected[question.qid, default: []]
        if !picks.isEmpty { return picks.sorted().joined(separator: ", ") }
        return freeText[question.qid] ?? ""
    }

    /// Lock every question in order; the last lock resolves the batch.
    /// An unanswered question locks as "" (= skip, same as single clarify).
    private func submitAll() {
        guard !isSubmitting else { return }
        isSubmitting = true
        submitError = nil
        Task {
            for question in request.questions {
                let outcome = await controller.respondClarifyQuestion(
                    requestID: request.requestID,
                    questionID: question.qid,
                    answer: composedAnswer(question))
                switch outcome {
                case .progress:
                    continue
                case .completed, .expired:
                    isSubmitting = false
                    if controller.store.pendingClarify == nil { dismiss() }
                    return
                case .failed:
                    isSubmitting = false
                    submitError = controller.errorMessage
                        ?? "The answer didn't reach the server — try again."
                    return
                }
            }
            // Every question locked but the server still reports remaining
            // qids (shouldn't happen — qid mismatch would 4002 as .failed).
            isSubmitting = false
            if controller.store.pendingClarify == nil { dismiss() }
        }
    }

    private func skipAll() {
        guard !isSubmitting else { return }
        isSubmitting = true
        submitError = nil
        Task {
            let outcome = await controller.skipBatchClarify(requestID: request.requestID)
            isSubmitting = false
            switch outcome {
            case .delivered, .expired:
                if controller.store.pendingClarify == nil { dismiss() }
            case .failed:
                submitError = controller.errorMessage
                    ?? "The answer didn't reach the server — try again."
            }
        }
    }
}

/// Inline failure row for the blocking-prompt sheets: the sheet stays up so
/// the answer can be retried.
struct SubmitErrorSection: View {
    let error: String?

    var body: some View {
        if let error {
            Section {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
        }
    }
}

/// Scroll reading pairing the bottom distance with the content height, so
/// the action can tell user scrolls (height unchanged) apart from content
/// growth (height changed) — only the former may release the pin.
private struct BottomGeometry: Equatable {
    var distance: CGFloat
    var contentHeight: CGFloat
}


