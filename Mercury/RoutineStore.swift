import ChatCore
import Foundation
import MercuryKit
import Observation

/// One profile's routines, for the Routines sheet: the list, what is running
/// now, and the actions on it.
@MainActor @Observable
final class RoutineStore {
    let profile: String
    private(set) var jobs: [CronJob] = []
    private(set) var loading = false
    /// False on a server without the dashboard's cron routes: it can only
    /// list, pause and delete, and its prompts may be cut.
    private(set) var canManage = false
    var errorMessage: String?

    @ObservationIgnored private let connection: () -> HermesConnection?
    @ObservationIgnored var claimSettleTime: Duration = .seconds(1)
    /// Routines started here whose request hasn't returned. It can take as
    /// long as the run does.
    private var starting: Set<String> = []
    private var stopping: Set<String> = []
    /// The newest load wins: polls, `cron.changed` and actions overlap.
    @ObservationIgnored private var generation = 0

    init(profile: String, connection: @escaping () -> HermesConnection?) {
        self.profile = profile
        self.connection = connection
    }

    func job(_ id: String) -> CronJob? { jobs.first { $0.jobID == id } }
    func isRunning(_ job: CronJob) -> Bool { job.isRunning || starting.contains(job.jobID) }
    func isStopping(_ job: CronJob) -> Bool { stopping.contains(job.jobID) }
    var anyRunning: Bool { jobs.contains(where: isRunning) }

    func load() async {
        guard let connection = connection() else { return }
        generation += 1
        let mine = generation
        loading = true
        defer { if mine == generation { loading = false } }
        do {
            let loaded = try await fetch(connection)
            guard mine == generation else { return }
            jobs = loaded.jobs
            canManage = loaded.full
            stopping = stopping.filter { id in jobs.contains { $0.jobID == id && $0.isRunning } }
            errorMessage = nil
        } catch {
            guard mine == generation, !Self.isCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func fetch(_ connection: HermesConnection) async throws -> (jobs: [CronJob], full: Bool) {
        do {
            return (try await connection.rest.cronJobs(profile: profile), true)
        } catch HermesError.httpError(status: 404, _), HermesError.httpError(status: 405, _) {
            let list = try await connection.listCronJobs(profile: profile)
            // An unscoped answer (older gateway) contains every profile's
            // jobs, so fall back to the namespace filter.
            return (
                list.scopedToProfile ? list.jobs : list.jobs.filter { $0.belongsToBot(named: profile) },
                false
            )
        }
    }

    /// Reload while something runs, so its end shows without a refresh.
    func followRuns(every interval: Duration = .seconds(3)) async {
        while anyRunning, !Task.isCancelled {
            guard (try? await Task.sleep(for: interval)) != nil else { return }
            await load()
        }
    }

    func setEnabled(_ job: CronJob, _ enabled: Bool) async {
        await act { try await $0.setCronJobEnabled(jobID: job.jobID, enabled: enabled, profile: self.profile) }
    }

    func remove(_ job: CronJob) async {
        await act { try await $0.removeCronJob(jobID: job.jobID, profile: self.profile) }
    }

    /// Start a run. Returns when the server answers, perhaps only when the
    /// run ends; the server finishes it whether or not anyone waits.
    func run(_ job: CronJob) async {
        guard let connection = connection(), !isRunning(job) else { return }
        starting.insert(job.jobID)
        var failure: String?
        do {
            try await connection.rest.runCronJob(jobID: job.jobID, profile: profile)
        } catch HermesError.httpError(status: 409, _) {
            failure = "“\(job.displayName)” is already running."
        } catch let error as HermesError {
            failure = error.localizedDescription
        } catch {
            // The connection dropped, not the run: the reload says how it went.
        }
        await load()
        // A server that hands the run to its gateway answers once it is
        // claimed, which can be just before the list shows it.
        for _ in 0..<3 where failure == nil {
            guard let now = self.job(job.jobID), !now.isRunning, now.lastRunAt == job.lastRunAt else { break }
            try? await Task.sleep(for: claimSettleTime)
            await load()
        }
        starting.remove(job.jobID)
        if let failure { errorMessage = failure }
    }

    func stop(_ job: CronJob) async {
        guard let connection = connection() else { return }
        stopping.insert(job.jobID)
        var failure: String?
        do {
            if try await !connection.rest.stopCronJobRun(jobID: job.jobID, profile: profile) {
                stopping.remove(job.jobID)
            }
        } catch {
            stopping.remove(job.jobID)
            failure = error.localizedDescription
        }
        await load()
        if let failure { errorMessage = failure }
    }

    /// Create the routine, or save the edit. Throws with the server's reason.
    func save(_ draft: RoutineDraft) async throws {
        guard let connection = connection() else { throw URLError(.notConnectedToInternet) }
        let fields = draft.fields()
        if let original = draft.original {
            guard !fields.isEmpty else { return }
            _ = try await connection.rest.updateCronJob(
                jobID: original.jobID, fields: fields, profile: profile)
        } else {
            _ = try await connection.rest.createCronJob(fields, profile: profile)
        }
        await load()
    }

    func runs(of job: CronJob, limit: Int) async throws -> [CronRun] {
        guard let connection = connection() else { throw URLError(.notConnectedToInternet) }
        return try await connection.rest.cronJobRuns(jobID: job.jobID, profile: profile, limit: limit)
    }

    /// Extra places to send results. The editor works without them.
    func deliveryTargets() async -> [CronDeliveryTarget] {
        (try? await connection()?.rest.cronDeliveryTargets(profile: profile)) ?? []
    }

    /// The chat a run left behind. Cron sessions aren't in the session list,
    /// so this builds the row from the run, as the Inbox does.
    func session(for run: CronRun, of job: CronJob) -> SessionSummary? {
        guard let sessionID = run.sessionID else { return nil }
        return SessionSummary(
            json: .object([
                "session_id": .string(sessionID), "title": .string(run.title ?? job.displayName),
                "profile": .string(profile), "source": "cron",
            ]))
    }

    private func act(_ action: (HermesConnection) async throws -> Void) async {
        guard let connection = connection() else { return }
        var failure: String?
        do { try await action(connection) } catch { failure = error.localizedDescription }
        await load()
        if let failure { errorMessage = failure }
    }

    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}
