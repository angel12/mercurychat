import Foundation
import MercuryKit

/// The routine editor's working copy. An edit sends only what changed, so a
/// schedule, prompt or destination the user left alone stays as stored.
public struct RoutineDraft: Equatable, Sendable {
    public enum Problem: Equatable, Sendable {
        case name, schedule, prompt
    }

    /// nil for a new routine. Must be a REST row: a `cron.manage` one can
    /// hold a cut prompt.
    public let original: CronJob?
    public var name: String
    public var prompt: String
    public var schedule: RoutineSchedule
    public var deliver: String
    private let originalSchedule: RoutineSchedule?

    public init(deliver: String, now: Date = Date(), calendar: Calendar = .current) {
        original = nil
        originalSchedule = nil
        name = ""
        prompt = ""
        schedule = RoutineSchedule(now: now, calendar: calendar)
        self.deliver = deliver
    }

    public init(_ job: CronJob, now: Date = Date(), calendar: Calendar = .current) {
        original = job
        name = job.displayName
        prompt = job.prompt ?? ""
        schedule = RoutineSchedule(job.scheduleSpec, text: job.schedule, now: now, calendar: calendar)
        originalSchedule = schedule
        deliver = Self.destination(of: job)
    }

    /// What stops it from being saved, if anything.
    public var problem: Problem? {
        if schedule.expression == nil { return .schedule }
        // A new routine without a name is named after its prompt.
        if original != nil, Self.trimmed(name).isEmpty { return .name }
        let runsWithoutPrompt =
            original.map { $0.isScriptOnly || $0.hasScript || !$0.skills.isEmpty } ?? false
        if Self.trimmed(prompt).isEmpty, !runsWithoutPrompt { return .prompt }
        return nil
    }

    public var hasChanges: Bool { !fields().isEmpty }

    /// Everything for a new routine, only the changes for an existing one.
    public func fields() -> CronJobFields {
        let name = Self.trimmed(name)
        guard let original else {
            return CronJobFields(
                name: name.isEmpty ? nil : name, prompt: Self.trimmed(prompt),
                schedule: schedule.expression, deliver: deliver)
        }
        var fields = CronJobFields()
        if name != original.displayName {
            fields.name = original.nameTag.isEmpty ? name : "\(original.nameTag) \(name)"
        }
        if prompt != original.prompt ?? "" { fields.prompt = prompt }
        if schedule.expression != originalSchedule?.expression { fields.schedule = schedule.expression }
        if deliver != Self.destination(of: original) { fields.deliver = deliver }
        return fields
    }

    private static func destination(of job: CronJob) -> String {
        job.deliver.flatMap { $0.isEmpty ? nil : $0 } ?? "local"
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The editor's "Send results to" choices.
public enum RoutineDestinations {
    public struct Choice: Equatable, Sendable, Identifiable {
        public var id: String
        public var label: String
        public var isReady: Bool

        public init(id: String, label: String, isReady: Bool = true) {
            self.id = id
            self.label = label
            self.isReady = isReady
        }
    }

    /// The Inbox where the server has one, then the server's targets, then
    /// the routine's own destination when nothing above matches it. Other
    /// bots' chats are left out: a routine reports to its own bot.
    public static func choices(
        targets: [CronDeliveryTarget], profile: String, inbox: Bool, current: String
    ) -> [Choice] {
        var choices = [Choice(id: "local", label: label("local", profile: profile))]
        if inbox { choices.append(Choice(id: "inbox", label: label("inbox", profile: profile))) }
        for target in targets where target.id != "local" && target.id != "inbox" {
            if target.id.hasPrefix("bot-chat:"), target.id != "bot-chat:\(profile)" { continue }
            choices.append(
                Choice(
                    id: target.id,
                    label: target.id.hasPrefix("bot-chat:")
                        ? label(target.id, profile: profile) : target.name,
                    isReady: target.isReady))
        }
        if !choices.contains(where: { $0.id == current }) {
            choices.append(Choice(id: current, label: label(current, profile: profile)))
        }
        return choices
    }

    /// A stored `deliver` value in words. It can name several, by comma.
    public static func label(_ deliver: String, profile: String) -> String {
        deliver.split(separator: ",").map { part in
            let target = part.trimmingCharacters(in: .whitespaces)
            switch target {
            case "local": return "Past runs only"
            case "inbox": return "Inbox"
            case "origin": return "Where it was set up"
            case "bot-chat", "bot-chat:\(profile)": return "Bot Chat"
            default:
                if target.hasPrefix("bot-chat:") { return "\(target.dropFirst(9))'s Bot Chat" }
                // A platform, perhaps with a room: `matrix:!room`.
                let platform = target.split(separator: ":").first.map(String.init) ?? target
                return platform.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }.joined(separator: ", ")
    }
}
