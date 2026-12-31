import ChatCore
import Foundation
import MercuryKit
import Observation
import os

/// Asks a server's Mercury Push plugin to keep an activity up to date while
/// the app is suspended. It outlives the connection it came from, so an
/// activity can still be taken back after a disconnect.
@MainActor protocol AgentActivityPushes: AnyObject {
    func register(_ activity: PushLiveActivity, profile: String) async -> AgentActivityRegistration
    func unregister(_ activityID: String, profile: String) async
}

enum AgentActivityRegistration: Sendable {
    case registered
    /// The plugin or its relay is too old. Don't ask again on this connection.
    case unsupported
    case failed
}

/// Shows turns the user started on this device as Live Activities.
///
/// iOS suspends the app soon after it leaves the screen, so an activity has
/// one of two leases. The app's own updates last two minutes and are renewed
/// while it runs and is connected. Once the plugin has the activity's push
/// token, pushes update it, and the lease is the plugin's 20 minutes. When a
/// lease runs out, the activity says that it is out of date.
///
/// Platform-neutral: `system` is nil where there are no Live Activities.
@MainActor
final class AgentLiveActivityCoordinator {
    private static let log = Logger(subsystem: "com.spencermcguire.mercurychat", category: "agent-activity")

    /// A turn that ends sooner shows nothing.
    static let minimumTurn: TimeInterval = 4
    /// A queued message's turn begins within this, and keeps the activity.
    static let endGrace: TimeInterval = 3
    static let localLease: TimeInterval = 120
    static let pushLease: TimeInterval = 1200
    static let retryInterval: TimeInterval = 60
    /// How long an ending stays on the Lock Screen.
    static let endingShown: TimeInterval = 300
    static let maximumActivities = 3
    static let defaultsKey = "agentActivities"

    /// What the app shows now. Built from observed values by `AppModel`.
    struct Snapshot {
        struct Chat {
            var id: UUID
            var profile: String?
            var sessionID: String?
            var title: String?
            /// False while the chat opens: its state isn't known yet.
            var isReady: Bool
            /// Nil when no turn runs.
            var state: PushLiveActivity.State?
            var outcome: TranscriptStore.TurnOutcome?
            /// Prompts sent from here that Hermes accepted.
            var sends: Int
            /// The voice conversation has this session, and its own activity.
            var inVoice: Bool
        }
        /// The server the app is on, nil without a connection.
        var server: String?
        /// The socket is up, so what the chats say is current.
        var isConnected = false
        var isOn = true
        var showsTitles = false
        var chats: [Chat] = []
        var pushes: (any AgentActivityPushes)?
        /// Paired profiles whose plugin has the Live Activity routes.
        var pushProfiles: Set<String> = []
    }

    /// Kept across launches: what each activity belongs to.
    private struct Record: Codable, Equatable {
        let link: UUID
        let activityID: String
        let server: String
        let profile: String
        var sessionID: String
        var hasTitle: Bool
        var isRegistered = false
        /// Over, and kept so that a tap still finds its chat: a tap opens the
        /// app first, which can end the activity before the link arrives.
        var ended = false
    }

    /// What this process knows about an activity that isn't over.
    private struct Live {
        struct Registration: Equatable { var token: String, sessionID: String }
        var chat: UUID?
        var content: AgentActivityContent
        var staleDate: Date
        var token: String?
        var registered: Registration?
        var registering = false
        var retryAt: Date?
        /// Where it was registered.
        var pushes: (any AgentActivityPushes)?
    }

    /// The turn a chat is in, or just finished.
    private struct Turn {
        /// `sends` when the last turn ended: more means a turn of ours.
        var usedSends = 0
        var since: Date?
        var idleSince: Date?
        var sendsAtIdle = 0
        /// Running without a send of ours.
        var isElsewhere = false
        var link: UUID?
        /// Dismissed by the user, refused by iOS, or in the voice conversation.
        var skipped = false
    }

    private let system: (any AgentLiveActivitySystem)?
    private let clock: any AgentActivityClock
    private let defaults: UserDefaults
    private var snapshot = Snapshot()
    private var records: [Record]
    private var live: [UUID: Live] = [:]
    private var turns: [UUID: Turn] = [:]
    private var unsupported: Set<String> = []
    private var launched = false
    private var isActive = true
    private var canStart = true
    private var deadline: Date?
    private var observation = 0
    /// System calls run one at a time, in order: no update after its end.
    private var queue: Task<Void, Never>?
    private var requests: [UUID: Task<Void, Never>] = [:]

    init(
        system: (any AgentLiveActivitySystem)?, clock: any AgentActivityClock = SystemAgentActivityClock(),
        defaults: UserDefaults = .standard
    ) {
        self.system = system
        self.clock = clock
        self.defaults = defaults
        records = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([Record].self, from: $0) } ?? []
        system?.onToken = { [weak self] in self?.tokenChanged($0, $1) }
        system?.onGone = { [weak self] in self?.activityGone($0, $1) }
    }

    static func makeSystem() -> (any AgentLiveActivitySystem)? {
        #if os(iOS)
            ActivityKitAgentLiveActivitySystem()
        #else
            nil
        #endif
    }

    // MARK: From the app

    /// Follow `source` from now on, instead of any earlier one.
    func observe(_ source: @escaping @MainActor @Sendable () -> Snapshot?) {
        guard system != nil else { return }
        observation += 1
        follow(source, observation)
    }

    private func follow(_ source: @escaping @MainActor @Sendable () -> Snapshot?, _ current: Int) {
        guard current == observation else { return }
        let value = withObservationTracking {
            source()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.follow(source, current) }
        }
        if let value { apply(value) }
    }

    func apply(_ snapshot: Snapshot) {
        self.snapshot = snapshot
        refresh()
    }

    /// Keep what an earlier process started if pushes still update it, for
    /// the server the app is about to connect to. End everything else.
    func appLaunched(server: String?) {
        guard let system, !launched else { return }
        launched = true
        var kept: Set<UUID> = []
        for activity in system.existing {
            if let record = records.first(where: { $0.activityID == activity.id && !$0.ended }), record.isRegistered,
                activity.phase == .active, record.server == server, system.isEnabled
            {
                live[record.link] = Live(content: activity.content, staleDate: activity.staleDate ?? clock.now)
                kept.insert(record.link)
                system.watch(activity.id)
            } else {
                endOnScreen(activity.id)
            }
        }
        for index in records.indices where !kept.contains(records[index].link) { records[index].ended = true }
        save()
        refresh()
    }

    func appBecameActive() {
        isActive = true
        canStart = true
        guard let system, launched else { return }
        // The user is looking at the app: endings have done their job.
        for activity in system.existing {
            guard let record = records.first(where: { $0.activityID == activity.id && !$0.ended }) else {
                endOnScreen(activity.id)
                continue
            }
            switch activity.phase {
            case .active: break
            case .over: activityGone(activity.id, .ended)
            // With no chat to ask, nothing here can bring it up to date.
            case .stale: if live[record.link]?.chat == nil { end(record.link) }
            }
        }
        for link in live.keys { live[link]?.retryAt = nil }
        refresh()
    }

    /// Last chance to start one: iOS allows it only while the app is in front.
    func appLeavingForeground() {
        isActive = false
        refresh()
    }

    func appEnteredBackground() {
        canStart = false
        refresh(renewing: true)
    }

    /// The app leaves `server` for good: a disconnect, sign-out, switch or
    /// removal. A lost connection isn't one.
    func left(server: String) {
        for record in records where record.server == server {
            if record.ended { endOnScreen(record.activityID) } else { end(record.link) }
        }
        records.removeAll { $0.server == server }
        save()
        turns = [:]
        unsupported = []
    }

    /// The chat an activity's link opens.
    func route(for url: URL) -> PushTapRoute? {
        guard let link = AgentActivityLink.link(in: url), let record = records.first(where: { $0.link == link })
        else { return nil }
        return PushTapRoute(serverKey: record.server, profile: record.profile, sessionID: record.sessionID)
    }

    /// Waits for queued system calls and requests to the plugin (tests).
    func settled() async {
        while let request = requests.first?.value { await request.value }
        await queue?.value
    }

    // MARK: From the system

    private func tokenChanged(_ id: String, _ token: String) {
        guard let record = records.first(where: { $0.activityID == id && !$0.ended }) else { return }
        live[record.link]?.token = token
        refresh()
    }

    private func activityGone(_ id: String, _ reason: AgentActivityGone) {
        guard let index = records.firstIndex(where: { $0.activityID == id && !$0.ended }) else { return }
        let record = records[index]
        for (chat, turn) in turns where turn.link == record.link {
            turns[chat]?.link = nil
            turns[chat]?.skipped = true
        }
        unregister(record)
        live[record.link] = nil
        records[index].ended = true
        if reason == .ended, isActive { endOnScreen(id) }
        save()
        refresh()
    }

    // MARK: Deciding

    /// Bring every activity in line with the snapshot and the time.
    private func refresh(renewing: Bool = false) {
        guard let system, launched else { return }
        let now = clock.now
        deadline = nil
        endWhatDoesNotBelong(system)
        turns = turns.filter { id, _ in snapshot.chats.contains { $0.id == id } }
        if snapshot.server != nil, snapshot.isConnected {
            for chat in snapshot.chats where chat.isReady { follow(chat, system, now) }
            for link in Array(live.keys) { registerIfNeeded(link, now) }
            for (link, state) in live {
                guard let chat = state.chat, snapshot.chats.contains(where: { $0.id == chat && $0.isReady }) else {
                    continue
                }
                let lease = lease(link)
                if renewing || state.staleDate.timeIntervalSince(now) <= lease / 2 { show(link, state.content, now) }
                wake(at: live[link]!.staleDate.addingTimeInterval(-lease / 2))
            }
        }
        clock.wake(at: deadline) { [weak self] in self?.refresh() }
    }

    private func endWhatDoesNotBelong(_ system: any AgentLiveActivitySystem) {
        for record in records where !record.ended {
            let state = live[record.link]
            if !system.isEnabled {
                end(record.link)
            } else if let server = snapshot.server {
                let isOpen = state?.chat.map { id in snapshot.chats.contains { $0.id == id } } ?? false
                if record.server != server || !snapshot.isOn || (record.hasTitle && !snapshot.showsTitles) {
                    end(record.link)
                } else if !isOpen {
                    // Its chat was closed. Pushes can still tell how the turn goes.
                    if record.isRegistered { live[record.link]?.chat = nil } else { end(record.link) }
                }
            }
        }
    }

    private func follow(_ chat: Snapshot.Chat, _ system: any AgentLiveActivitySystem, _ now: Date) {
        var turn = turns[chat.id] ?? Turn()
        defer { turns[chat.id] = turn }
        if let link = turn.link, live[link] == nil { turn.link = nil }
        if turn.link == nil, let record = record(of: chat), live[record.link]?.chat == nil {
            turn.link = record.link
            turn.since = live[record.link]?.content.startedAt
            live[record.link]?.chat = chat.id
        }

        guard let state = chat.state else {
            guard turn.since != nil else { return }
            if turn.idleSince == nil {
                turn.idleSince = now
                turn.sendsAtIdle = chat.sends
            }
            let end = turn.idleSince!.addingTimeInterval(Self.endGrace)
            guard now >= end else { return wake(at: end) }
            if let link = turn.link { self.end(link, chat.outcome) }
            turn = Turn(usedSends: turn.sendsAtIdle)
            return
        }

        if turn.idleSince != nil || turn.since == nil { turn.since = now }
        turn.idleSince = nil
        if chat.sends <= turn.usedSends {
            turn.isElsewhere = true
        } else if turn.isElsewhere {
            // Ours followed another device's with no pause between them.
            turn.isElsewhere = false
            if turn.link == nil { turn.since = now }
        }
        if chat.inVoice {
            if let link = turn.link { end(link) }
            turn.link = nil
            turn.skipped = true
        }
        let content = AgentActivityContent(
            state: .init(rawValue: state.rawValue)!, since: Int(turn.since!.timeIntervalSince1970))
        if let link = turn.link {
            if let index = records.firstIndex(where: { $0.link == link }), let id = chat.sessionID,
                records[index].sessionID != id
            {
                records[index].sessionID = id  // compaction gives a chat a new one
                save()
            }
            if live[link]?.content != content { show(link, content, now) }
            return
        }
        guard chat.sends > turn.usedSends, !turn.skipped, snapshot.isOn, canStart, system.isEnabled,
            live.count < Self.maximumActivities, record(of: chat) == nil,
            let server = snapshot.server, let profile = chat.profile, let sessionID = chat.sessionID
        else { return }
        let start = turn.since!.addingTimeInterval(isActive ? Self.minimumTurn : 0)
        guard now >= start else { return wake(at: start) }
        let title = snapshot.showsTitles ? chat.title : nil
        let link = UUID()
        let staleDate = now.addingTimeInterval(Self.localLease)
        do {
            let id = try system.start(
                link: link, title: title, content: content, staleDate: staleDate,
                pushes: snapshot.pushProfiles.contains(profile))
            live[link] = Live(chat: chat.id, content: content, staleDate: staleDate)
            records.append(
                Record(
                    link: link, activityID: id, server: server, profile: profile, sessionID: sessionID,
                    hasTitle: title != nil))
            turn.link = link
            save()
        } catch .notInFront {
            canStart = false
        } catch {
            turn.skipped = true
            Self.log.error("Live Activity didn't start: \(String(describing: error), privacy: .public)")
        }
    }

    /// The activity that already shows this chat's session.
    private func record(of chat: Snapshot.Chat) -> Record? {
        records.first {
            !$0.ended && $0.server == snapshot.server && $0.profile == chat.profile && $0.sessionID == chat.sessionID
        }
    }

    private func wake(at date: Date) { deadline = min(deadline ?? date, date) }

    private func lease(_ link: UUID) -> TimeInterval {
        records.first { $0.link == link }?.isRegistered == true ? Self.pushLease : Self.localLease
    }

    private func show(_ link: UUID, _ content: AgentActivityContent, _ now: Date) {
        guard let system, let id = records.first(where: { $0.link == link })?.activityID else { return }
        let staleDate = now.addingTimeInterval(lease(link))
        live[link]?.content = content
        live[link]?.staleDate = staleDate
        enqueue { await system.update(id, content: content, staleDate: staleDate) }
    }

    /// Nil `outcome`: take it away, because there's no ending to show or none is known.
    private func end(_ link: UUID, _ outcome: TranscriptStore.TurnOutcome? = nil) {
        guard let system, let index = records.firstIndex(where: { $0.link == link }) else { return }
        let record = records[index]
        let since = live[link]?.content.since ?? 0
        unregister(record)
        live[link] = nil
        records[index].ended = true
        let state: AgentActivityContent.State? =
            switch outcome {
            case .finished: .finished
            case .failed: .failed
            case .stopped, nil: nil
            }
        if let state, !isActive {
            let content = AgentActivityContent(state: state, since: since)
            let dismissal = clock.now.addingTimeInterval(Self.endingShown)
            enqueue { await system.end(record.activityID, content: content, dismissal: dismissal) }
        } else {
            endOnScreen(record.activityID)
        }
        save()
    }

    private func endOnScreen(_ id: String) {
        guard let system else { return }
        enqueue { await system.end(id, content: nil, dismissal: nil) }
    }

    // MARK: Pushes

    private func registerIfNeeded(_ link: UUID, _ now: Date) {
        guard let index = records.firstIndex(where: { $0.link == link }), let state = live[link] else { return }
        let record = records[index]
        guard let pushes = snapshot.pushes, snapshot.pushProfiles.contains(record.profile) else {
            // Notifications were turned off: the plugin has forgotten it.
            if state.registered != nil { forgetRegistration(link) }
            return
        }
        guard let token = state.token, !state.registering, !unsupported.contains(record.profile),
            state.registered != .init(token: token, sessionID: record.sessionID)
        else { return }
        if let retryAt = state.retryAt, retryAt > now { return wake(at: retryAt) }
        let asked = Live.Registration(token: token, sessionID: record.sessionID)
        let activity = PushLiveActivity(
            id: link.uuidString, token: token, sessionID: record.sessionID,
            state: .init(rawValue: state.content.state.rawValue) ?? .working, since: state.content.startedAt)
        live[link]?.registering = true
        live[link]?.pushes = pushes
        request { [weak self] in
            let result = await pushes.register(activity, profile: record.profile)
            guard let self else { return }
            guard self.live[link] != nil, let index = self.records.firstIndex(where: { $0.link == link }) else {
                // It ended meanwhile.
                if result == .registered { await pushes.unregister(activity.id, profile: record.profile) }
                return
            }
            self.live[link]?.registering = false
            switch result {
            case .registered:
                self.live[link]?.registered = asked
                self.live[link]?.retryAt = nil
                if !self.records[index].isRegistered {
                    self.records[index].isRegistered = true
                    self.save()
                    if self.live[link]?.chat != nil { self.show(link, self.live[link]!.content, self.clock.now) }
                }
            case .unsupported:
                self.unsupported.insert(record.profile)
                self.forgetRegistration(link)
            case .failed:
                self.live[link]?.retryAt = self.clock.now.addingTimeInterval(Self.retryInterval)
            }
            self.refresh()
        }
    }

    private func forgetRegistration(_ link: UUID) {
        live[link]?.registered = nil
        guard let index = records.firstIndex(where: { $0.link == link }), records[index].isRegistered else { return }
        records[index].isRegistered = false
        save()
        // Its lease was the plugin's.
        guard let state = live[link] else { return }
        if state.chat == nil { end(link) } else { show(link, state.content, clock.now) }
    }

    /// Best effort: the plugin also drops an activity when its turn ends, and
    /// when Apple says that it is gone.
    private func unregister(_ record: Record) {
        guard record.isRegistered,
            let pushes = live[record.link]?.pushes ?? (record.server == snapshot.server ? snapshot.pushes : nil)
        else { return }
        request { await pushes.unregister(record.link.uuidString, profile: record.profile) }
    }

    // MARK: Plumbing

    private func request(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        requests[id] = Task { @MainActor [weak self] in
            await work()
            self?.requests[id] = nil
        }
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let prior = queue
        queue = Task { @MainActor in
            await prior?.value
            await work()
        }
    }

    private func save() {
        // An ending is on the Lock Screen for minutes: the last few are plenty.
        let stale = records.filter(\.ended).dropLast(10).map(\.link)
        records.removeAll { stale.contains($0.link) }
        defaults.set(try? JSONEncoder().encode(records), forKey: Self.defaultsKey)
    }
}
