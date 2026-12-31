import ChatCore
import MercuryKit
import SwiftUI

/// Sidebar, laid out like Mercury Voice's browser in three pages:
///  1. profile picker (or the Bots roster, on the Bots tab)
///  2. recent sessions for the selected profile, plus "new session" and
///     "choose a workspace" actions
///  3. workspaces (projects.tree, or the flat-list fallback), each listing
///     its sessions
/// The pages push inside the sidebar column's own stack; a session row
/// selects the window's route, which the split view shows as the detail.
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowNavigation.self) private var navigation
    @State private var path: [Page] = []
    @State private var renameTarget: SessionSummary?
    @State private var renameText = ""
    @State private var deleteTarget: SessionSummary?
    @State private var branchFailure: BranchFailure?
    @State private var botSearch = ""
    @State private var showHiddenBots = false
    @State private var newBotShown = false
    @State private var notificationsShown = false
    @State private var gadgetsShown = false
    @State private var appLockShown = false
    @AppStorage(ScheduledSessionFilter.preferenceKey) private var hideScheduled = false
    @AppStorage(WorkLog.expandPreferenceKey) private var expandWorkLogs = false

    enum Page: Hashable {
        case sessions
        case workspaces
        case inbox
        case servers
    }

    var body: some View {
        NavigationStack(path: $path) {
            rootPage
                .navigationDestination(for: Page.self) { page in
                    // The row menus' prompts present from the pushed page:
                    // on iPhone the collapsed split view nests this stack in
                    // the sidebar column, and a prompt hung on the stack
                    // itself never shows over a pushed page.
                    sessionRowPrompts(Group {
                        switch page {
                        case .sessions: sessionsPage
                        case .workspaces: workspacesPage
                        case .inbox: InboxView()
                        case .servers: ServersView()
                        }
                    })
                    #if os(macOS)
                        // macOS 26: the system back button of a stack in a
                        // split view's sidebar column sets the pushed page's
                        // top safe-area inset to the whole column height, so
                        // the page lays out 0pt tall and draws blank. Hide it
                        // and push our own back button into the toolbar.
                        .navigationBarBackButtonHidden(true)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button {
                                    if !path.isEmpty { path.removeLast() }
                                } label: {
                                    Label("Back", systemImage: "chevron.backward")
                                }
                            }
                        }
                    #endif
                }
        }
        #if os(iOS)
            .sheet(isPresented: $notificationsShown) { NotificationSettingsView() }
            .sheet(isPresented: $gadgetsShown) { GadgetListView() }
        #endif
        #if !os(macOS)
            .sheet(isPresented: $appLockShown) {
                if let lock = model.appLock { AppLockSettingsView(lock: lock) }
            }
        #endif
    }

    // MARK: Page 1 — profiles (or bots)

    private var rootPage: some View {
        @Bindable var navigation = navigation
        return List(selection: $navigation.route) {
            tabSection

            if model.resolvedSidebarTab == .bots {
                botsSections
            } else {
                profilesSection
                errorSection
                if model.savedEndpoints.count > 1 {
                    Section {
                        pageButton(.servers) { Label("All Servers", systemImage: "server.rack") }
                    }
                }
            }
        }
        .overlay {
            if model.resolvedSidebarTab == .bots && model.botsLoading && model.bots.isEmpty {
                ProgressView("Loading bots…")
            }
        }
        .navigationTitle(model.endpoint.map(model.serverName) ?? "Mercury Chat")
        .task(id: model.sidebarTab) {
            if model.resolvedSidebarTab == .bots { await model.loadBots() }
        }
        .refreshable {
            if model.resolvedSidebarTab == .bots {
                await model.loadBots(force: true)
            } else {
                await model.refreshProjects()
            }
        }
        .toolbar {
            newSessionToolbarItem
            #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        notificationsShown = true
                    } label: {
                        Label("Notifications", systemImage: "bell")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        gadgetsShown = true
                    } label: {
                        Label("Gadgets", systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
            #endif
            ToolbarItem(placement: .cancellationAction) {
                Menu {
                    #if !os(macOS)
                        // macOS has this in Settings › General.
                        Toggle("Hide Scheduled Sessions", isOn: $hideScheduled)
                        Toggle("Expand Work Logs", isOn: $expandWorkLogs)
                        Button("App Lock…") { appLockShown = true }
                        Divider()
                    #endif
                    Button("All Servers") { if path.last != .servers { path.append(.servers) } }
                    Link("Privacy Policy", destination: MercuryLinks.privacyPolicy)
                    Divider()
                    Button("Disconnect", role: .destructive) { Task { await model.leaveServer() } }
                } label: {
                    Label("Server", systemImage: "server.rack")
                }
            }
        }
    }

    private var tabSection: some View {
        return Section {
            Picker(
                "Sidebar",
                selection: Binding(
                    get: { model.resolvedSidebarTab },
                    set: { model.sidebarTab = $0 })
            ) {
                ForEach(model.availableSidebarTabs, id: \.self) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    @ViewBuilder
    private var profilesSection: some View {
        Section("Profile") {
            if model.profilesLoading && model.profiles.isEmpty {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Loading profiles (this can take a while)…")
                        .foregroundStyle(.secondary)
                }
            } else if model.profiles.isEmpty {
                // No profile list (older backend, or the read failed): the
                // sessions page still works, unscoped.
                pageButton(.sessions) {
                    Label("All sessions", systemImage: "bubble.left.and.bubble.right")
                }
            }
            ForEach(model.profiles) { profile in
                Button {
                    path.append(.sessions)
                    Task { await model.selectProfile(profile.name) }
                } label: {
                    profileRow(profile)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func profileRow(_ profile: ProfileInfo) -> some View {
        HStack {
            VStack(alignment: .leading) {
                HStack(spacing: 6) {
                    Text(profile.displayName).font(.body.weight(.medium))
                    if profile.isDefault {
                        Text("default")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                }
                let subtitle = profileSubtitle(profile)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.selectedProfile == profile.name {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.tint)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        // Whole row is the hit target, not just the text.
        .contentShape(Rectangle())
    }

    private func profileSubtitle(_ profile: ProfileInfo) -> String {
        var parts: [String] = []
        if let model = profile.model { parts.append(model) }
        if let provider = profile.provider { parts.append(provider) }
        if let skills = profile.skillCount { parts.append("\(skills) skills") }
        return parts.joined(separator: " · ")
    }

    // MARK: Page 1 (Bots tab) — roster

    @ViewBuilder
    private var botsSections: some View {
        Section {
            TextField("Search bots", text: $botSearch)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
            Button {
                newBotShown = true
            } label: {
                Label("New Bot", systemImage: "plus")
            }
        }
        .sheet(isPresented: $newBotShown) { NewBotSheet() }

        let rows = visibleBots
        Section {
            ForEach(rows) { bot in
                BotRow(bot: bot)
            }
            if rows.isEmpty && !model.botsLoading {
                Text(botSearch.isEmpty ? "No bots yet" : "No bots match")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
        } footer: {
            let hiddenCount = model.bots.filter(\.hidden).count
            if hiddenCount > 0 {
                Button {
                    showHiddenBots.toggle()
                } label: {
                    Label(
                        showHiddenBots
                            ? "Hide hidden bots"
                            : "Show \(hiddenCount) hidden bot\(hiddenCount == 1 ? "" : "s")",
                        systemImage: showHiddenBots ? "eye.slash" : "eye")
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
        }

        if let error = model.botsError {
            Section {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    /// Show pinned bots first, then sort by activity and name.
    private var visibleBots: [BotSummary] {
        let query = botSearch.trimmingCharacters(in: .whitespaces).lowercased()
        return model.bots
            .filter { showHiddenBots || !$0.hidden }
            .filter {
                query.isEmpty || $0.title.lowercased().contains(query)
                    || $0.name.lowercased().contains(query)
            }
            .sorted { a, b in
                if a.pinned != b.pinned { return a.pinned }
                let dateA = a.lastActivity ?? .distantPast
                let dateB = b.lastActivity ?? .distantPast
                if dateA != dateB { return dateA > dateB }
                return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            }
    }

    // MARK: Page 2 — sessions for the selected profile

    private var sessionsPage: some View {
        @Bindable var navigation = navigation
        return List(selection: $navigation.route) {
            if model.inboxAvailable {
                Section {
                    pageButton(.inbox) {
                        HStack {
                            Label("Inbox", systemImage: "tray")
                            Spacer()
                            if let count = model.inbox?.unreadCount, count > 0 {
                                Text("\(min(count, 99))\(count > 99 ? "+" : "")")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(.tint, in: Capsule())
                                    .accessibilityLabel("\(count) unread")
                            }
                        }
                    }
                }
            }
            Section {
                Button {
                    newSession(cwd: nil)
                } label: {
                    Label("New session", systemImage: "square.and.pencil")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                pageButton(.workspaces) {
                    Label("Choose a workspace", systemImage: "folder")
                }
            }
            errorSection
            Section("Recent sessions") {
                if model.browseLoading && model.recentSessions.isEmpty {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Loading sessions…").foregroundStyle(.secondary)
                    }
                } else if model.recentSessions.isEmpty {
                    Text("No sessions yet for this profile.")
                        .foregroundStyle(.secondary)
                } else if visibleRecents.isEmpty {
                    Text("Only scheduled sessions so far.")
                        .foregroundStyle(.secondary)
                }
                ForEach(SessionBranchTree.nestedRows(visibleRecents)) { row in
                    sessionRow(row)
                }
            }
        }
        // Hiding fetches a deeper recents page, so refetch on a flip.
        .onChange(of: hideScheduled) { Task { await model.refreshProjects() } }
        .navigationTitle(model.profileDisplayName(model.selectedProfile) ?? "Sessions")
        .refreshable { await model.refreshProjects() }
        .toolbar { newSessionToolbarItem }
    }

    private var visibleRecents: [SessionSummary] {
        ScheduledSessionFilter.visible(
            model.recentSessions, hidingScheduled: hideScheduled, limit: AppModel.recentSessionsShown)
    }

    // MARK: Page 3 — workspaces

    private var workspacesPage: some View {
        @Bindable var navigation = navigation
        return List(selection: $navigation.route) {
            errorSection
            if model.browseLoading && model.projectTree == nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Loading workspaces…").foregroundStyle(.secondary)
                }
            } else if (model.projectTree?.projects ?? []).isEmpty {
                Text("No workspaces yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.projectTree?.projects ?? []) { project in
                workspaceSection(project)
            }
        }
        .navigationTitle("Workspaces")
        .refreshable { await model.refreshProjects() }
        .toolbar { newSessionToolbarItem }
    }

    /// The Home bucket stays as its own group — it holds the sessions that
    /// belong to no workspace, which the recents page may have aged out.
    private func workspaceSection(_ project: ProjectInfo) -> some View {
        Section(project.isHomeBucket ? "Home" : project.name) {
            if let path = project.primaryPath {
                Text(path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if project.primaryPath != nil || project.isHomeBucket {
                Button {
                    newSession(cwd: project.primaryPath)
                } label: {
                    Label(
                        project.isHomeBucket ? "New session (no workspace)" : "New session in workspace",
                        systemImage: "square.and.pencil"
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
            ForEach(
                SessionBranchTree.nestedRows(
                    ScheduledSessionFilter.visible(project.previewSessions, hidingScheduled: hideScheduled))
            ) { row in
                sessionRow(row)
            }
            if project.previewSessions.isEmpty, let count = project.sessionCount, count > 0 {
                Text("\(count) sessions")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
        }
    }

    // MARK: Shared pieces

    private var newSessionToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            // ⌘N lives on the menu command, which targets the focused
            // window (#112) — a shortcut here too would collide with it.
            Button {
                newSession(cwd: nil)
            } label: {
                Label("New Session", systemImage: "square.and.pencil")
            }
        }
    }

    /// New session in the current tab's flow: a chat, or on the Voice tab a
    /// fresh voice conversation.
    private func newSession(cwd: String?) {
        if model.resolvedSidebarTab == .voice {
            model.openVoice(
                .new(cwd: cwd, profile: model.selectedProfile, request: UUID()), in: navigation)
        } else {
            model.requestNewSession(cwd: cwd, in: navigation)
        }
    }

    /// A row that pushes `page`, drawn like a navigation link. A plain
    /// NavigationLink(value:) would compete with the list's route selection.
    private func pageButton<Content: View>(
        _ page: Page, @ViewBuilder label: () -> Content
    ) -> some View {
        Button {
            path.append(page)
        } label: {
            HStack {
                label()
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var errorSection: some View {
        if let error = model.browseError {
            Section {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                Button("Retry") {
                    Task { await model.refreshProjects() }
                }
                .disabled(model.browseLoading)
            }
        }
    }

    @ViewBuilder
    private func sessionRow(_ row: SessionListRow) -> some View {
        let session = row.summary.scoped(to: model.selectedProfile)
        if model.resolvedSidebarTab == .voice {
            Button {
                model.openVoice(
                    .session(
                        storedID: session.storedID, title: session.title,
                        profile: session.profile ?? model.selectedProfile),
                    in: navigation)
            } label: {
                sessionRowLabel(row, glyph: "mic")
                    .padding(.leading, row.isNested ? 16 : 0)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { sessionContextMenu(session) }
        } else {
            NavigationLink(value: AppModel.Route.session(session)) {
                sessionRowLabel(row, glyph: nil)
                    .padding(.leading, row.isNested ? 16 : 0)
            }
            .contextMenu { sessionContextMenu(session) }
        }
    }

    private func sessionRowLabel(_ row: SessionListRow, glyph: String?) -> some View {
        HStack(spacing: 8) {
            if let glyph {
                Image(systemName: glyph).foregroundStyle(.tint)
            }
            if row.isNested {
                Image(systemName: "arrow.turn.down.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Branch")
            }
            sessionRowText(row)
            if glyph != nil { Spacer(minLength: 0) }
        }
    }

    private func sessionRowText(_ row: SessionListRow) -> some View {
        let session = row.summary.scoped(to: model.selectedProfile)
        return
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if session.pinned {
                        Image(systemName: "pin.fill").font(.caption2)
                    }
                    Text(row.displayTitle)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    if let updated = session.updatedAt {
                        Text(updated, format: .relative(presentation: .named))
                    }
                    if let branch = session.gitBranch {
                        Label(branch, systemImage: "arrow.triangle.branch")
                    }
                    if let count = session.messageCount {
                        Text("\(count) messages")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
    }

    @ViewBuilder
    private func sessionContextMenu(_ session: SessionSummary) -> some View {
        Group {
            // Canonical Bot Chats resolve by their exact title — renaming one
            // severs its bot's forever-chat (AppModel.renameSession refuses
            // too; hiding the item explains less but confuses least). The
            // gateway resurrects an archived one on the next lookup, so
            // Archive would quietly undo itself; hide that too.
            let canonical = BotChatPolicy.isCanonicalRow(rootTitle: nil, title: session.title)
            if !canonical {
                Button {
                    renameText = session.title ?? ""
                    renameTarget = session
                } label: {
                    Label("Rename…", systemImage: "pencil")
                }
            }
            Button {
                Task { await model.togglePin(session) }
            } label: {
                Label(
                    session.pinned ? "Unpin" : "Pin",
                    systemImage: session.pinned ? "pin.slash" : "pin")
            }
            if model.sessionTools.isAvailable(.branch) {
                Button {
                    startBranch(
                        BranchRequest(
                            sessionID: session.storedID, throughRowID: nil,
                            profile: session.profile ?? model.selectedProfile,
                            replacesOpenChat: isOpenHere(session)))
                } label: {
                    Label("Branch", systemImage: "arrow.triangle.branch")
                }
                .disabled(model.branchesInFlight.contains(session.storedKey))
            }
            if !canonical {
                Button {
                    Task { await model.archiveSession(session) }
                } label: {
                    Label("Archive", systemImage: "archivebox")
                }
            }
            Divider()
            Button(role: .destructive) {
                deleteTarget = session
            } label: {
                Label("Delete…", systemImage: "trash")
            }
        }
    }

    /// The row is this window's open chat: its branch opens in its place.
    private func isOpenHere(_ session: SessionSummary) -> Bool {
        if case .session(let open)? = navigation.route { return open.storedKey == session.storedKey }
        return false
    }

    /// Rename, delete and branch-failure prompts for the session rows'
    /// context menus.
    private func sessionRowPrompts(_ content: some View) -> some View {
        content
            .alert("Rename Session", isPresented: renameAlertShown) {
                TextField("Title", text: $renameText)
                Button("Rename") {
                    if let target = renameTarget {
                        Task { await model.renameSession(target, to: renameText) }
                    }
                    renameTarget = nil
                }
                Button("Cancel", role: .cancel) { renameTarget = nil }
            }
            .confirmationDialog(
                "Delete \"\(deleteTarget?.title ?? "this session")\"? This removes its transcript from the server.",
                isPresented: deleteDialogShown,
                titleVisibility: .visible
            ) {
                Button("Delete Session", role: .destructive) {
                    if let target = deleteTarget {
                        Task { await model.deleteSession(target) }
                    }
                    deleteTarget = nil
                }
                Button("Cancel", role: .cancel) { deleteTarget = nil }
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

    private func startBranch(_ request: BranchRequest) {
        Task {
            if case .failed(let message) = await model.branch(request, in: navigation) {
                branchFailure = BranchFailure(request: request, message: message)
            }
        }
    }

    private var renameAlertShown: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })
    }

    private var deleteDialogShown: Binding<Bool> {
        Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } })
    }
}

extension AppModel.SidebarTab {
    var title: String {
        switch self {
        case .sessions: "Sessions"
        case .bots: "Bots"
        case .voice: "Voice"
        }
    }
}
