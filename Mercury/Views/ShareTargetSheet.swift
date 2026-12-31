import ChatCore
import MercuryKit
import SwiftUI

/// Which chat gets what another app shared.
struct ShareTargetSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowNavigation.self) private var navigation
    let share: ShareInbox.Share
    @AppStorage(ScheduledSessionFilter.preferenceKey) private var hideScheduled = false

    var body: some View {
        NavigationStack {
            List {
                Section { summary }
                Section {
                    if let open = openChat {
                        target("The chat you have open", systemImage: "bubble.left.and.text.bubble.right", open)
                    }
                    target(
                        "New session", systemImage: "square.and.pencil", .newSession(cwd: nil, request: UUID()))
                }
                if !bots.isEmpty {
                    Section("Bots") {
                        ForEach(bots) { bot in
                            target(bot.title, systemImage: "person.crop.circle", .botChat(model.botChatTarget(for: bot)))
                        }
                    }
                }
                Section {
                    if model.browseLoading && model.recentSessions.isEmpty { ProgressView() }
                    ForEach(recents) { row in
                        target(
                            row.displayTitle, systemImage: "bubble.left",
                            .session(row.summary.scoped(to: model.selectedProfile)))
                    }
                } header: {
                    Text("Recent sessions")
                } footer: {
                    if !model.browseLoading && recents.isEmpty { Text("No sessions yet for this profile.") }
                }
            }
            .navigationTitle("Choose a Chat")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not Now") { model.deferShares(in: navigation) }
                }
                ToolbarItem(placement: .primaryAction) { profileMenu }
            }
        }
        .task { if model.botModeSupported == true { await model.loadBots() } }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(share.files, id: \.self) { file in
                Label((file as NSString).lastPathComponent, systemImage: "paperclip").lineLimit(1)
            }
            if !share.text.isEmpty { Text(share.text).lineLimit(4) }
            Button("Delete", role: .destructive) { model.discardShare(in: navigation) }
                .buttonStyle(.borderless)
                .font(.callout)
        }
    }

    @ViewBuilder private var profileMenu: some View {
        if model.profiles.count > 1 {
            Menu(model.profileDisplayName(model.selectedProfile) ?? "Profile") {
                ForEach(model.profiles) { profile in
                    Button(profile.displayName) { Task { await model.selectProfile(profile.name) } }
                }
            }
        }
    }

    private func target(_ title: String, systemImage: String, _ route: AppModel.Route) -> some View {
        Button {
            model.sendShare(to: route, in: navigation)
        } label: {
            Label(title, systemImage: systemImage)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var openChat: AppModel.Route? {
        switch navigation.route {
        case .session, .newSession, .botChat: navigation.route
        case .voice, nil: nil
        }
    }

    private var bots: [BotSummary] {
        model.botModeSupported == true ? model.bots.filter { !$0.hidden } : []
    }

    private var recents: [SessionListRow] {
        SessionBranchTree.nestedRows(
            ScheduledSessionFilter.visible(
                model.recentSessions, hidingScheduled: hideScheduled, limit: AppModel.recentSessionsShown))
    }
}
