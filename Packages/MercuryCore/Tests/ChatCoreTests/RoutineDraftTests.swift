import Foundation
import MercuryKit
import Testing

@testable import ChatCore

@Suite("Routine schedule and draft")
struct RoutineDraftTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Denver")!
        return calendar
    }()
    /// 31 December 2026, 12:00 in Denver.
    private static let now = Date(timeIntervalSince1970: 1_798_743_600)

    private func pick(_ stored: CronSchedule?, text: String? = nil) -> RoutineSchedule {
        RoutineSchedule(stored, text: text, now: Self.now, calendar: Self.calendar)
    }

    private func job(_ fields: [String: JSONValue] = [:]) throws -> CronJob {
        var row: [String: JSONValue] = [
            "id": "j1", "name": "[bot:sol] Digest", "prompt": "Summarise", "deliver": "matrix:!room",
            "schedule": ["kind": "cron", "expr": "30 6 * * 1-5"], "schedule_display": "weekdays at 6:30",
        ]
        row.merge(fields) { $1 }
        return try #require(CronJob(json: .object(row)))
    }

    private func draft(_ job: CronJob) -> RoutineDraft {
        RoutineDraft(job, now: Self.now, calendar: Self.calendar)
    }

    @Test(arguments: [
        ("0 * * * *", RoutineSchedule.Frequency.hourly), ("0 9 * * *", .daily), ("5 14 * * 1-5", .weekdays),
        ("0 9 * * 0", .weekly), ("0 9 31 * *", .monthly),
        ("30 * * * *", .custom), ("0 6-22 * * *", .custom), ("*/5 9 * * *", .custom), ("0 9 1 1 *", .custom),
        ("0 9 1 * 1", .custom), ("61 9 * * *", .custom), ("0 9 * * MON", .custom),
    ])
    func cronExpressionsRoundTrip(expression: String, frequency: RoutineSchedule.Frequency) {
        let schedule = pick(.cron(expression))
        #expect(schedule.frequency == frequency)
        #expect(schedule.expression == expression)
    }

    @Test func intervalsKeepTheirCadence() {
        #expect(pick(.interval(minutes: 45)).expression == "every 45m")
        #expect(pick(.interval(minutes: 120)).expression == "every 2h")
        #expect(pick(.interval(minutes: 2880)).expression == "every 2d")
        #expect(pick(.interval(minutes: 60)).frequency == .hourly)
    }

    /// The offset is the server's: showing the phone's equivalent would move
    /// the time the user picked.
    @Test func aSingleRunKeepsTheServersClock() {
        let schedule = pick(.once("2027-01-02T09:05:00+09:00"))
        #expect(schedule.frequency == .once)
        #expect(schedule.expression == "2027-01-02T09:05")
    }

    @Test func aNewRoutineStartsDailyAtNine() {
        var schedule = RoutineSchedule(now: Self.now, calendar: Self.calendar)
        #expect(schedule.expression == "0 9 * * *")
        schedule.frequency = .once
        #expect(schedule.expression == "2027-01-01T09:00")
        schedule.frequency = .custom
        #expect(schedule.expression == nil)
    }

    @Test func summariesReadAsWords() {
        func words(_ stored: CronSchedule) -> String {
            pick(stored).summary(locale: Locale(identifier: "en_US"))
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }
        #expect(words(.cron("0 4 * * *")) == "Every day at 4:00 AM")
        #expect(words(.cron("0 9 * * 0")) == "Every Sunday at 9:00 AM")
        #expect(words(.cron("0 9 * * 7")) == "Every Sunday at 9:00 AM")
        #expect(words(.once("2027-01-02T09:05:00-07:00")) == "Once, Jan 2, 2027 at 9:05 AM")
        #expect(words(.interval(minutes: 60)) == "Every hour")
        #expect(words(.interval(minutes: 120)) == "Every 2 hours")
        #expect(words(.interval(minutes: 1440)) == "Every day")
        #expect(words(.cron("30 * * * *")) == "Every hour at 30 minutes past")
        #expect(words(.cron("0 6-22 * * *")) == "0 6-22 * * *")
    }

    @Test func anUntouchedEditSendsNothing() throws {
        for schedule: JSONValue in [
            ["kind": "cron", "expr": "0 9 * * 7"], ["kind": "interval", "minutes": 60],
            ["kind": "once", "run_at": "2027-01-02T09:05:30-07:00"], ["kind": "lunar"],
        ] {
            #expect(!draft(try job(["schedule": schedule])).hasChanges)
        }
    }

    @Test func anEditSendsOnlyWhatChanged() throws {
        var draft = draft(try job())
        draft.name = "Morning digest "
        #expect(draft.fields() == CronJobFields(name: "[bot:sol] Morning digest"))
        draft.name = "Digest"
        draft.schedule.frequency = .daily
        #expect(draft.fields() == CronJobFields(schedule: "30 6 * * *"))
        draft.deliver = "inbox"
        #expect(draft.fields() == CronJobFields(schedule: "30 6 * * *", deliver: "inbox"))
    }

    @Test func aNewRoutineSendsEverything() {
        var draft = RoutineDraft(deliver: "inbox", now: Self.now, calendar: Self.calendar)
        #expect(draft.problem == .prompt)
        draft.prompt = " Say hi "
        #expect(draft.problem == nil)
        #expect(draft.fields() == CronJobFields(prompt: "Say hi", schedule: "0 9 * * *", deliver: "inbox"))
        draft.schedule.frequency = .custom
        #expect(draft.problem == .schedule)
    }

    @Test func onlyAgentRoutinesNeedAPrompt() throws {
        var agent = draft(try job())
        agent.prompt = "  "
        #expect(agent.problem == .prompt)
        agent.prompt = "x"
        agent.name = ""
        #expect(agent.problem == .name)
        #expect(draft(try job(["prompt": "", "no_agent": true, "script": "a.sh"])).problem == nil)
        #expect(draft(try job(["prompt": "", "skills": ["mail"]])).problem == nil)
    }

    @Test func destinationsKeepAnUnlistedOne() {
        let targets = [
            CronDeliveryTarget(id: "local", name: "Local (save only)"),
            CronDeliveryTarget(id: "matrix", name: "Matrix", isReady: false),
            CronDeliveryTarget(id: "bot-chat:sol", name: "Bot Chat (sol)"),
            CronDeliveryTarget(id: "bot-chat:luna", name: "Bot Chat (luna)"),
        ]
        let choices = RoutineDestinations.choices(
            targets: targets, profile: "sol", inbox: true, current: "matrix:!room")
        #expect(choices.map(\.id) == ["local", "inbox", "matrix", "bot-chat:sol", "matrix:!room"])
        #expect(choices.map(\.isReady) == [true, true, false, true, true])
        #expect(
            RoutineDestinations.label("origin,bot-chat:luna", profile: "sol")
                == "Where it was set up, luna's Bot Chat")
    }
}
