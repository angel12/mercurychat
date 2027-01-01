import Foundation
import MercuryKit
import Observation

/// Every saved server with its latest chats, for the All Servers page. Only
/// one server has the live connection; the others are read over REST with
/// their saved sign-ins, side by side, so a slow one holds nothing up.
@MainActor @Observable
final class ServerList {
    enum Status: Equatable {
        case loading
        case ready([SessionSummary])
        case signInNeeded
        /// Plain HTTP the user hasn't agreed to use: nothing was sent to it.
        case unencrypted
        case unreachable(String)
    }

    struct Row: Identifiable, Equatable {
        /// `ServerEndpoint.key`.
        var id: String { endpoint.key }
        var endpoint: ServerEndpoint
        var status: Status
    }

    nonisolated static let chatsShown = 5

    private(set) var rows: [Row] = []
    /// The newest refresh wins.
    @ObservationIgnored private var generation = 0

    func refresh(_ model: AppModel) async {
        generation += 1
        let mine = generation
        let endpoints = model.savedEndpoints
        // Chats already shown stay until their server answers again.
        rows = endpoints.map { endpoint in
            let known = rows.first { $0.id == endpoint.key }?.status ?? .loading
            // Try Again shows that it's trying.
            if case .unreachable = known { return Row(endpoint: endpoint, status: .loading) }
            return Row(endpoint: endpoint, status: known)
        }
        await withTaskGroup(of: (String, Status).self) { group in
            for endpoint in endpoints {
                group.addTask {
                    (endpoint.key, await model.latestChats(on: endpoint, limit: Self.chatsShown))
                }
            }
            for await (key, status) in group {
                guard mine == generation, !Task.isCancelled,
                    let index = rows.firstIndex(where: { $0.id == key })
                else { continue }
                rows[index].status = status
            }
        }
    }
}

extension AppModel {
    /// The connected server, then the other saved ones. The connected one may
    /// not be saved: that happens once its sign-in is proven, and a server
    /// that needs none has nothing to save.
    var savedEndpoints: [ServerEndpoint] {
        // `endpoint` outlives a disconnect.
        let connected = connection == nil ? nil : endpoint
        let others = savedServers.compactMap { try? ServerEndpoint.parse($0.urlString).endpoint }
            .filter { $0.key != connected?.key }
        return (connected.map { [$0] } ?? []) + others
    }

    func latestChats(on endpoint: ServerEndpoint, limit: Int) async -> ServerList.Status {
        guard let authenticator = borrowAuthenticator(for: endpoint) else {
            return savedCredentials(for: endpoint) == nil ? .signInNeeded : .unencrypted
        }
        defer { returnAuthenticator(authenticator, for: endpoint) }
        do {
            let chats = try await HermesRESTClient(endpoint: endpoint, authenticator: authenticator)
                .profileSessions(
                    profile: "all", limit: limit,
                    excludeSources: ScheduledSessionFilter.excludedSources(
                        hidingScheduled: ScheduledSessionFilter.isHiding()))
            // Pinned chats come on top of the limit, however old.
            let latest = chats.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            return .ready(Array(latest.prefix(limit)))
        } catch HermesError.unauthorized, HermesError.sessionExpired {
            return .signInNeeded
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    /// Open a chat on any saved server in `window`, switching to that server
    /// first when it isn't the connected one. Asks before losing work.
    func open(_ chat: SessionSummary, on serverKey: String, in window: WindowNavigation) async {
        await openPushRoute(
            PushTapRoute(
                serverKey: serverKey, profile: chat.profile ?? "default", sessionID: chat.storedID),
            in: window)
    }

    func isSaved(serverKey: String) -> Bool { savedServer(serverKey) != nil }

    /// Forget a server: its sign-in and drafts go too. Removing the connected
    /// one disconnects.
    func removeServer(serverKey: String) {
        if let server = savedServer(serverKey) { forgetServer(server) }
    }

    func savedServer(_ key: String) -> SavedServer? {
        savedServers.first { (try? ServerEndpoint.parse($0.urlString).endpoint.key) == key }
    }

    /// Switch to a saved server without opening a chat. No profile has an
    /// empty name, so the server's default one stays selected.
    func switchTo(serverKey: String, in window: WindowNavigation) async {
        guard serverKey != endpoint?.key else { return }
        await openPushRoute(PushTapRoute(serverKey: serverKey, profile: "", sessionID: nil), in: window)
    }
}
